function Install-RecycleGuard {
    <#
    .SYNOPSIS
        安装/卸载"回收站看门狗"计划任务：体积超过阈值就自动清空并记账。
    .DESCRIPTION
        当某个应用习惯性地把临时文件"删除"进回收站，而又不遵守系统回收站配额时，
        看门狗是唯一不依赖应用修复的止血手段。任务只处理当前用户自己的回收站目录。
    .PARAMETER Volume
        监控的卷。
    .PARAMETER ThresholdGB
        超过该体积才清空。
    .PARAMETER IntervalMinutes
        检查间隔。
    .PARAMETER Uninstall
        卸载任务。
    .EXAMPLE
        Install-RecycleGuard -Volume C -ThresholdGB 4 -IntervalMinutes 30
    #>
    [CmdletBinding(SupportsShouldProcess = $true)]
    param(
        [string]$Volume = 'C',
        [int]$ThresholdGB = 4,
        [int]$IntervalMinutes = 30,
        [string]$TaskName = 'WinSpaceForensics-RecycleGuard',
        [switch]$Uninstall
    )

    if ($Uninstall) {
        if ($PSCmdlet.ShouldProcess($TaskName, '卸载计划任务')) {
            schtasks /delete /tn $TaskName /f 2>&1 | Out-Null
            $wrapper = Join-Path $env:LOCALAPPDATA 'WinSpaceForensics\recycle-guard.ps1'
            if (Test-Path -LiteralPath $wrapper) {
                Remove-Item -LiteralPath $wrapper -Force -ErrorAction SilentlyContinue
            }
            Write-Host "已卸载：$TaskName"
        }
        return
    }

    $moduleRoot = Split-Path -Parent $PSScriptRoot
    $psd1 = Join-Path $moduleRoot 'WinSpaceForensics.psd1'

    $dir = Join-Path $env:LOCALAPPDATA 'WinSpaceForensics'
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $wrapper = Join-Path $dir 'recycle-guard.ps1'
    $logPath = Join-Path $dir 'recycle-guard.log'

    $body = @"
<#
    由 WinSpaceForensics 的 Install-RecycleGuard 生成，随模块版本更新可被覆盖。
    作用：回收站超过阈值时清空，避免"应用把临时文件删进回收站"这一路径无限吃盘。
#>
param([int]`$ThresholdGB = $ThresholdGB)
Import-Module '$psd1' -Force -ErrorAction Stop
`$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
`$bin = Join-Path '$($Volume.TrimEnd(':')):\`$Recycle.Bin' `$sid
if (-not (Test-Path -LiteralPath `$bin)) { return }
# 用 `$I 记录声明大小统计：顶层 Length 会漏掉被删文件夹的内容，阈值判断会失灵
`$iFiles = @(Get-ChildItem -LiteralPath `$bin -Force -File -ErrorAction SilentlyContinue | Where-Object { `$_.Name -like '`$I*' })
`$bytes = [int64]0
foreach (`$f in `$iFiles) {
    try {
        `$b = [IO.File]::ReadAllBytes(`$f.FullName)
        if (`$b.Length -ge 16) { `$bytes += [BitConverter]::ToInt64(`$b, 8) }
    } catch { }
}
`$gb = [math]::Round(`$bytes / 1GB, 2)
if (`$gb -lt `$ThresholdGB) { return }
`$r = Clear-RecycleBinFast -Volume '$($Volume.TrimEnd(':'))' -Confirm:`$false
`$line = '{0}  {1} GB / {2} 条 -> 清空 {3} MB，用时 {4}s' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), `$gb, `$iFiles.Count, `$r.MBFreed, `$r.Seconds
Add-Content -LiteralPath '$logPath' -Value `$line -Encoding UTF8
"@

    if (-not $PSCmdlet.ShouldProcess($wrapper, '写入看门狗脚本')) { return }
    [IO.File]::WriteAllText($wrapper, $body, [Text.UTF8Encoding]::new($true))

    $taskArgs = '-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -ThresholdGB {1}' -f $wrapper, $ThresholdGB
    $create = schtasks /create /tn $TaskName /tr "powershell.exe $taskArgs" /sc minute /mo $IntervalMinutes /rl LIMITED /f 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw "创建计划任务失败：$($create -join ' ')"
    }

    return [pscustomobject]@{
        TaskName        = $TaskName
        Wrapper         = $wrapper
        LogPath         = $logPath
        Volume          = $Volume.TrimEnd(':')
        ThresholdGB     = $ThresholdGB
        IntervalMinutes = $IntervalMinutes
    }
}