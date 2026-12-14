function Invoke-SpaceDiagnosis {
    <#
    .SYNOPSIS
        一次跑完"采样 → 归因 → 结论 → 处置建议"，输出 Markdown 报告。
    .DESCRIPTION
        把零散的取证动作编排成流水线：
          1. 采前快照；
          2. 观察窗口内空间与回收站的变化速率；
          3. 解析回收站 $I 记录，定位是谁扔的、扔了什么；
          4. 可选：对该目录做 SACL 取证，确定发起进程；
          5. 生成结论、风险等级与处置建议。

        结论由规则产生（见 RulesApplied），不做黑箱推断。
    .PARAMETER Volume
        诊断的卷。
    .PARAMETER Seconds
        观察窗口。
    .PARAMETER AuditPath
        需要做删除归属取证的目录（需管理员权限）。
    .PARAMETER ReportPath
        Markdown 报告落盘路径；省略则只输出对象。
    .EXAMPLE
        Invoke-SpaceDiagnosis -Volume C -Seconds 90 -ReportPath .\report.md
    #>
    [CmdletBinding()]
    param(
        [string]$Volume = 'C',
        [int]$Seconds = 90,
        [string[]]$AuditPath,
        [string]$ReportPath
    )

    Write-Section "采集基线"
    $before = Get-SpaceSnapshot -Volume $Volume
    $binBefore = $before.RecycleBin | Where-Object { $_.Volume -eq $Volume.TrimEnd(':') }

    Write-Section "观察 $Seconds 秒"
    $drain = Watch-SpaceDrain -Seconds $Seconds -Interval 5 -Volume $Volume

    Write-Section "解析回收站归属"
    $detail = $null
    try { $detail = Get-RecycleBinDetail -Volume $Volume -Top 10 } catch { Write-Warning $_.Exception.Message }

    $audit = $null
    if ($AuditPath) {
        Write-Section "删除归属取证（SACL + 4663）"
        try {
            $audit = Start-DeleteAudit -Path $AuditPath -Seconds ([math]::Max(15, [int]($Seconds / 3)))
        }
        catch {
            Write-Warning "取证失败：$($_.Exception.Message)"
        }
    }

    # ---------- 规则引擎 ----------
    $findings = @()
    $level = 'OK'

    if ($drain.RecycleDeltaMB -gt 20 -or $drain.RecycleDeltaItems -gt 200) {
        $level = 'BAD'
        $findings += [pscustomobject]@{
            Rule    = 'R1-RecycleInflow'
            Level   = 'BAD'
            Finding = ("回收站在 {0} 分钟内被灌入 {1} MB / {2} 条" -f $drain.SpanMinutes, $drain.RecycleDeltaMB, $drain.RecycleDeltaItems)
            Action  = '这是"应用把临时文件当垃圾扔进回收站"的典型特征：对数据目录跑 Start-DeleteAudit 定进程，并安装 Install-RecycleGuard 止血。'
        }
    }
    elseif ($drain.RecycleDeltaMB -gt 0) {
        $findings += [pscustomobject]@{
            Rule    = 'R1-RecycleInflow'
            Level   = 'WARN'
            Finding = ("回收站有小幅增长：{0} MB / {1} 条" -f $drain.RecycleDeltaMB, $drain.RecycleDeltaItems)
            Action  = '持续观察；若与空闲时长同步增长，按 R1 处理。'
        }
        if ($level -eq 'OK') { $level = 'WARN' }
    }

    if ($drain.MinutesUntilFull -ne $null -and $drain.MinutesUntilFull -lt 1440) {
        $level = 'BAD'
        $findings += [pscustomobject]@{
            Rule    = 'R2-Exhaustion'
            Level   = 'BAD'
            Finding = ("按当前 {0} MB/分 的消耗速率，{1} 盘约 {2} 分钟后耗尽" -f [math]::Abs($drain.RateMBPerMinute), $Volume, $drain.MinutesUntilFull)
            Action  = '先止血（清空回收站/清理热点目录），再定位根因。'
        }
    }

    if ($detail -and $detail.TopOwners -and $detail.TotalMB -gt 0) {
        $top = $detail.TopOwners[0]
        $share = [math]::Round(($top.TotalMB / $detail.TotalMB) * 100, 1)
        if ($share -ge 80) {
            $findings += [pscustomobject]@{
                Rule    = 'R4-SingleOwner'
                Level   = 'WARN'
                Finding = ("{0} 占回收站的 {1}%（{2} MB / {3} 条）" -f $top.Owner, $share, $top.TotalMB, $top.Count)
                Action  = '单一来源说明是某个应用的清理路径问题，不是用户误删，可安全清空。'
            }
            if ($level -eq 'OK') { $level = 'WARN' }
        }
    }

    $maxHot = $before.Hotspots | Sort-Object Bytes -Descending | Select-Object -First 1
    if ($maxHot -and $maxHot.Bytes -gt 5GB) {
        $findings += [pscustomobject]@{
            Rule    = 'R3-Hotspot'
            Level   = 'WARN'
            Finding = ("最大热点目录：{0}（{1}）" -f $maxHot.Path, (Format-Size $maxHot.Bytes))
            Action  = '确认该目录是否为缓存/日志；属于可重建数据时按策略清理。'
        }
        if ($level -eq 'OK') { $level = 'WARN' }
    }

    if ($audit -and $audit.EventCount -gt 0 -and $audit.ByProcess.Count -gt 0) {
        $p = $audit.ByProcess[0]
        $findings += [pscustomobject]@{
            Rule    = 'R5-DeleteAttribution'
            Level   = 'INFO'
            Finding = ("{0} 秒内 {1} 次删除事件，发起进程：{2}（{3} 次，占 {4}%）" -f $audit.WindowSeconds, $audit.EventCount, $p.Process, $p.Count, [math]::Round(($p.Count / $audit.EventCount) * 100, 1))
            Action  = '把该进程与其数据目录一起纳入 issue 证据；不要先怀疑杀软或清理工具。'
        }
    }

    # ---------- 报告 ----------
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# 磁盘空间诊断报告")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine(("- 生成时间：{0}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss')))
    [void]$sb.AppendLine(("- 主机：{0}    卷：{1}" -f $env:COMPUTERNAME, $Volume))
    [void]$sb.AppendLine(("- 结论等级：**{0}**" -f $level))
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("## 速率")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine(("- 观察窗口：{0} 分钟（{1} 个采样点）" -f $drain.SpanMinutes, $drain.Samples))
    [void]$sb.AppendLine(("- 可用空间变化：{0} MB（{1} MB/分，折合 {2} GB/天）" -f $drain.FreeDeltaMB, $drain.RateMBPerMinute, $drain.RateGBPerDay))
    [void]$sb.AppendLine(("- 回收站变化：{0} MB / {1} 条" -f $drain.RecycleDeltaMB, $drain.RecycleDeltaItems))
    if ($drain.MinutesUntilFull -ne $null) {
        [void]$sb.AppendLine(("- 预计耗尽：{0} 分钟" -f $drain.MinutesUntilFull))
    }
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("## 结论")
    [void]$sb.AppendLine()
    if ($findings.Count -eq 0) {
        [void]$sb.AppendLine('未发现异常增长。')
    }
    else {
        foreach ($f in $findings) {
            [void]$sb.AppendLine(("### [{0}] {1}" -f $f.Level, $f.Rule))
            [void]$sb.AppendLine()
            [void]$sb.AppendLine($f.Finding)
            [void]$sb.AppendLine()
            [void]$sb.AppendLine(("建议：{0}" -f $f.Action))
            [void]$sb.AppendLine()
        }
    }

    if ($detail -and $detail.TopOwners) {
        [void]$sb.AppendLine("## 回收站归属 Top")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('| 归属 | 条数 | 体积 | 最早删除 | 最近删除 |')
        [void]$sb.AppendLine('| --- | --- | --- | --- | --- |')
        foreach ($o in $detail.TopOwners) {
            [void]$sb.AppendLine(("| {0} | {1} | {2} MB | {3} | {4} |" -f $o.Owner, $o.Count, $o.TotalMB, $o.FirstDelete, $o.LastDelete))
        }
        [void]$sb.AppendLine()
    }

    if ($audit) {
        [void]$sb.AppendLine("## 删除归属取证")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('| 进程 | 事件数 | 对象示例 |')
        [void]$sb.AppendLine('| --- | --- | --- |')
        foreach ($p in $audit.ByProcess) {
            [void]$sb.AppendLine(("| {0} | {1} | {2} |" -f $p.Process, $p.Count, $p.SamplePath))
        }
        [void]$sb.AppendLine()
    }

    if ($drain.TopProcessWriteIO -and $drain.TopProcessWriteIO.Count -gt 0) {
        [void]$sb.AppendLine("## 写入速率 Top 进程（IO 采样）")
        [void]$sb.AppendLine()
        [void]$sb.AppendLine('| 进程 | MB/s |')
        [void]$sb.AppendLine('| --- | --- |')
        foreach ($p in $drain.TopProcessWriteIO) {
            [void]$sb.AppendLine(("| {0} | {1} |" -f $p.Process, $p.MBPerSecond))
        }
        [void]$sb.AppendLine()
    }

    if ($ReportPath) {
        $full = [IO.Path]::GetFullPath($ReportPath)
        $dir = Split-Path -Parent $full
        if ($dir -and -not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        [IO.File]::WriteAllText($full, $sb.ToString(), [Text.UTF8Encoding]::new($false))
        Write-Host "报告已写入：$full"
    }

    return [pscustomobject]@{
        Level       = $level
        Drain       = $drain
        Recycle     = $detail
        Audit       = $audit
        Findings    = $findings
        ReportPath  = $ReportPath
    }
}