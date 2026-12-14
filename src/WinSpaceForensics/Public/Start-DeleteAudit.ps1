function Start-DeleteAudit {
    <#
    .SYNOPSIS
        对一个或多个目录做短期"谁在删东西"取证：SACL + 4663 审计，自动布置与回滚。
    .DESCRIPTION
        这是把"文件持续进回收站"从猜测变成证据的核心手段。原理：
          1. 在目标目录上挂一条成功审计的 SACL（继承到子项）；
          2. 打开对象访问 → 文件系统 的成功审计；
          3. 等待一段时间，从安全日志抓 4663 事件；
          4. 按发起进程分组，得到"谁在删"的确定答案；
          5. 无条件回滚 SACL 与审计策略，不留副作用。

        注意：PowerShell 5.1 的 Get-Acl / Set-Acl 没有 -Audit 参数，必须用 .NET 的
        DirectoryInfo.GetAccessControl('Audit')，否则 SACL 静默不生效、审计拿到 0 事件。
    .PARAMETER Path
        要监控的目录。
    .PARAMETER Seconds
        采集窗口。
    .PARAMETER MaxEvents
        最多解析多少条事件（安全日志可能很大）。
    .EXAMPLE
        Start-DeleteAudit -Path "$env:USERPROFILE\.dsh" -Seconds 20
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string[]]$Path,
        [int]$Seconds = 20,
        [int]$MaxEvents = 2000
    )

    if (-not (Test-IsAdmin)) {
        throw '需要管理员权限：请在提权的 PowerShell 中运行（SACL 与审计策略都需要提升）。'
    }

    $subCategory = '{0CCE921D-69AE-11D9-BED3-505054503030}'   # 对象访问 / 文件系统
    $auditBackup = Join-Path $env:TEMP ("winsf-audit-{0}.csv" -f ([guid]::NewGuid().ToString('N')))
    $touched = @()
    $addedRules = @()

    try {
        # 1) 备份当前审计策略，便于精确还原
        auditpol /backup /file:$auditBackup | Out-Null

        # 2) 挂 SACL
        # SACL 读写 API 因 PowerShell 版本而异：
        #   5.1 (.NET Framework)：DirectoryInfo 实例方法 GetAccessControl/SetAccessControl
        #   7.x (.NET Core)：实例方法不存在，必须用 FileSystemAclExtensions 静态扩展
        # 注意需要 SeSecurityPrivilege，这是提权运行的前置条件之一。
        foreach ($p in $Path) {
            if (-not (Test-Path -LiteralPath $p)) {
                Write-Warning "跳过不存在的路径：$p"
                continue
            }
            $di = [IO.DirectoryInfo]::new($p)
            $rule = [Security.AccessControl.FileSystemAuditRule]::new(
                'Everyone',
                'Delete, DeleteSubdirectoriesAndFiles',
                'ContainerInherit, ObjectInherit',
                'None',
                'Success')
            $acl = Get-WinsfDirectoryAuditAcl -Directory $di
            $acl.AddAuditRule($rule)
            Set-WinsfDirectoryAuditAcl -Directory $di -Acl $acl
            $touched += $p
            $addedRules += [pscustomobject]@{ Path = $p; Rule = $rule }
            Write-Verbose "已挂审计：$p"
        }

        # 3) 打开审计策略
        auditpol /set /subcategory:$subCategory /success:enable /failure:enable | Out-Null

        $start = Get-Date
        Start-Sleep -Seconds $Seconds
        $end = Get-Date

        # 4) 抓 4663
        $events = @(Get-WinEvent -FilterHashtable @{
                LogName   = 'Security'
                Id        = 4663
                StartTime = $start
                EndTime   = $end
            } -MaxEvents $MaxEvents -ErrorAction SilentlyContinue)

        # 按本次挂审计的路径前缀过滤：安全日志里可能有其他 SACL 审计源的 4663，不滤会混入归属
        $prefixes = @($touched | ForEach-Object { $_.TrimEnd('\') + '\' })
        $rows = foreach ($e in $events) {
            $objName = $null
            $procName = $null
            try { $objName = $e.Properties[6].Value } catch { }
            try { $procName = $e.Properties[11].Value } catch { }
            if ($prefixes.Count -gt 0) {
                $match = $false
                foreach ($pre in $prefixes) {
                    if ($objName -and ($objName.StartsWith($pre, [StringComparison]::OrdinalIgnoreCase) -or $objName -eq $pre.TrimEnd('\'))) { $match = $true; break }
                }
                if (-not $match) { continue }
            }
            $mask = $null
            try { $mask = $e.Properties[8].Value } catch { }
            [pscustomobject]@{
                Time        = $e.TimeCreated
                ProcessName = $procName
                ObjectName  = $objName
                AccessMask  = $mask
            }
        }

        $byProc = $rows |
            Group-Object ProcessName |
            ForEach-Object {
                [pscustomobject]@{
                    Process    = $_.Name
                    Count      = $_.Count
                    SamplePath = ($_.Group | Select-Object -First 3 | ForEach-Object { $_.ObjectName }) -join '; '
                }
            } |
            Sort-Object Count -Descending

        return [pscustomobject]@{
            WindowSeconds = [math]::Round(($end - $start).TotalSeconds, 1)
            Paths         = $touched
            EventCount    = $rows.Count
            ByProcess     = $byProc
            Events        = $rows
        }
    }
    finally {
        # 5) 回滚：先撤 SACL，再还原审计策略
        foreach ($entry in $addedRules) {
            try {
                $di = [IO.DirectoryInfo]::new($entry.Path)
                $acl = Get-WinsfDirectoryAuditAcl -Directory $di
                $acl.RemoveAuditRuleSpecific($entry.Rule)
                Set-WinsfDirectoryAuditAcl -Directory $di -Acl $acl
                Write-Verbose "已撤销审计：$($entry.Path)"
            }
            catch {
                Write-Warning "撤销 SACL 失败（$($entry.Path)）：$($_.Exception.Message)"
            }
        }

        if (Test-Path -LiteralPath $auditBackup) {
            auditpol /restore /file:$auditBackup | Out-Null
            Remove-Item -LiteralPath $auditBackup -Force -ErrorAction SilentlyContinue
        }
        else {
            auditpol /set /subcategory:$subCategory /success:disable /failure:disable | Out-Null
        }
    }
}