function Watch-SpaceDrain {
    <#
    .SYNOPSIS
        在一段时间窗口内持续采样，量化"空间被吃掉的速率"和"谁在写"。
    .DESCRIPTION
        只测一次体积无法区分"正常波动"和"持续泄漏"。这个命令给出速率与预计耗尽时间，
        解决的是"到底要不要现在处理"的判断问题。
    .PARAMETER Seconds
        总采样时长。
    .PARAMETER Interval
        采样间隔秒数。
    .PARAMETER Volume
        关注的卷（单卷；多卷请分别跑）。
    .PARAMETER IncludeProcessIO
        同时按进程采写入 IO 速率 Top 榜（依赖 Win32_PerfFormattedData_PerfProc_Process，取不到时自动跳过）。
    .EXAMPLE
        Watch-SpaceDrain -Seconds 120 -Volume C -IncludeProcessIO
    #>
    [CmdletBinding()]
    param(
        [int]$Seconds = 60,
        [int]$Interval = 5,
        [string]$Volume = 'C',
        [switch]$IncludeProcessIO
    )

    $vol = $Volume.TrimEnd(':')
    $series = New-Object System.Collections.ArrayList
    $ioTop = @{}

    $deadline = (Get-Date).AddSeconds($Seconds)
    # 单点算不出速率；$I 扫描在慢盘/5.1 上可能超过整个窗口，采样数 < 2 时无视 deadline 继续采
    while ((Get-Date) -lt $deadline -or $series.Count -lt 2) {
        $d = Get-PSDrive -Name $vol -ErrorAction SilentlyContinue
        $bin = Get-RecycleBinPath -Volume $vol
        $binItems = 0
        $binBytes = [int64]0
        if (Test-Path -LiteralPath $bin) {
            # 用 $I 记录声明大小统计：顶层 Length 会漏掉被删文件夹的内容
            $usage = Get-RecycleBinUsage -BinPath $bin
            $binItems = $usage.Items
            $binBytes = $usage.Bytes
        }

        $null = $series.Add([pscustomobject]@{
            At         = Get-Date
            FreeBytes  = [int64]$d.Free
            RecycleItems = $binItems
            RecycleBytes = $binBytes
        })

        if ($IncludeProcessIO) {
            try {
                # 用 IOWriteBytesPersec：IODataBytesPersec 含读流量，杀软扫描会霸榜误导排查方向
                Get-CimInstance Win32_PerfFormattedData_PerfProc_Process -ErrorAction Stop |
                    Where-Object { $_.Name -ne '_Total' -and $_.Name -ne 'Idle' -and $_.IOWriteBytesPersec -gt 0 } |
                    Sort-Object IOWriteBytesPersec -Descending |
                    Select-Object -First 8 |
                    ForEach-Object {
                        $key = $_.Name
                        if (-not $ioTop.ContainsKey($key)) { $ioTop[$key] = 0 }
                        if ($_.IOWriteBytesPersec -gt $ioTop[$key]) { $ioTop[$key] = [int64]$_.IOWriteBytesPersec }
                    }
            }
            catch {
                Write-Verbose "进程 IO 采样不可用：$($_.Exception.Message)"
            }
        }

        Start-Sleep -Seconds $Interval
    }

    $first = $series[0]
    $last = $series[$series.Count - 1]
    $spanMin = ($last.At - $first.At).TotalMinutes
    if ($spanMin -le 0) { $spanMin = 0.001 }

    $freeDeltaMB = [math]::Round(($last.FreeBytes - $first.FreeBytes) / 1MB, 1)
    $rateMBPerMin = [math]::Round($freeDeltaMB / $spanMin, 2)
    $recycleDeltaMB = [math]::Round(($last.RecycleBytes - $first.RecycleBytes) / 1MB, 2)

    $minutesUntilFull = $null
    if ($rateMBPerMin -lt 0) {
        $minutesUntilFull = [math]::Round(($last.FreeBytes / 1MB) / [math]::Abs($rateMBPerMin), 0)
    }

    $topProc = @()
    foreach ($k in ($ioTop.Keys | Sort-Object { $ioTop[$_] } -Descending | Select-Object -First 8)) {
        $topProc += [pscustomobject]@{
            Process      = $k
            MBPerSecond  = [math]::Round($ioTop[$k] / 1MB, 2)
        }
    }

    return [pscustomobject]@{
        Volume             = $vol
        Samples            = $series.Count
        SpanMinutes        = [math]::Round($spanMin, 2)
        FreeDeltaMB        = $freeDeltaMB
        RateMBPerMinute    = $rateMBPerMin
        RateGBPerDay       = [math]::Round($rateMBPerMin * 60 * 24 / 1024, 2)
        RecycleDeltaMB     = $recycleDeltaMB
        RecycleDeltaItems  = $last.RecycleItems - $first.RecycleItems
        MinutesUntilFull   = $minutesUntilFull
        TopProcessWriteIO  = $topProc
    }
}