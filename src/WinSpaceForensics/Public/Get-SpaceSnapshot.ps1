function Get-SpaceSnapshot {
    <#
    .SYNOPSIS
        采集一份磁盘占用快照：卷容量、回收站体积、重点目录体积。
    .DESCRIPTION
        快照是"变化归属"的基础：单独看一次体积说明不了问题，两次快照相减才能指出谁在涨。
        默认采集 %TEMP%、%LOCALAPPDATA%\Temp、Windows\Temp、Windows\SoftwareDistribution\Download、
        Windows\Logs 以及用户目录下的点目录（如各类工具的运行数据目录）。
    .PARAMETER Volume
        要采集的盘符，默认全部固定卷。
    .PARAMETER HotspotPath
        额外要测体积的目录，可以是通配符展开后的路径列表。
    .PARAMETER MaxSecondsPerPath
        单个目录的枚举时间预算，避免在大目录上卡住。
    #>
    [CmdletBinding()]
    param(
        [string[]]$Volume,
        [string[]]$HotspotPath,
        [int]$MaxSecondsPerPath = 20
    )

    if (-not $Volume) {
        $Volume = Get-PSDrive -PSProvider FileSystem |
            Where-Object { $_.Free -ne $null -and $_.Used -ne $null } |
            Select-Object -ExpandProperty Name
    }

    $volumes = @()
    foreach ($v in $Volume) {
        $d = Get-PSDrive -Name ($v.TrimEnd(':')) -ErrorAction SilentlyContinue
        if (-not $d) { continue }
        $volumes += [pscustomobject]@{
            Name    = $v.TrimEnd(':')
            FreeGB  = [math]::Round($d.Free / 1GB, 2)
            TotalGB = [math]::Round(($d.Free + $d.Used) / 1GB, 2)
        }
    }

    $bins = @()
    foreach ($v in $Volume) {
        $bin = Get-RecycleBinPath -Volume $v
        if (-not (Test-Path -LiteralPath $bin)) { continue }
        $items = @(Get-ChildItem -LiteralPath $bin -Force -ErrorAction SilentlyContinue)
        $bytes = ($items | Measure-Object -Property Length -Sum).Sum
        if (-not $bytes) { $bytes = [int64]0 }
        $bins += [pscustomobject]@{
            Volume = $v.TrimEnd(':')
            Path   = $bin
            Items  = $items.Count
            Bytes  = [int64]$bytes
        }
    }

    if (-not $HotspotPath) {
        $candidates = @(
            $env:TEMP
            (Join-Path $env:LOCALAPPDATA 'Temp')
            (Join-Path $env:WINDIR 'Temp')
            (Join-Path $env:WINDIR 'SoftwareDistribution\Download')
            (Join-Path $env:WINDIR 'Logs')
            (Join-Path $env:USERPROFILE '.cache')
        ) | Where-Object { $_ -and (Test-Path -LiteralPath $_) }
        $HotspotPath = $candidates | Select-Object -Unique
    }

    $hotspots = @()
    foreach ($p in $HotspotPath) {
        $s = Get-PathSize -Path $p -MaxSeconds $MaxSecondsPerPath
        $hotspots += [pscustomobject]@{
            Path      = $s.Path
            Bytes     = $s.Bytes
            Files     = $s.Files
            Truncated = $s.Truncated
        }
    }

    return [pscustomobject]@{
        CapturedAt = Get-Date
        Host       = $env:COMPUTERNAME
        Volumes    = $volumes
        RecycleBin = $bins
        Hotspots   = $hotspots
    }
}

function Compare-SpaceSnapshot {
    <#
    .SYNOPSIS
        对比两份快照，指出这段时间里谁在吃磁盘。
    .EXAMPLE
        $a = Get-SpaceSnapshot; Start-Sleep 300; $b = Get-SpaceSnapshot
        Compare-SpaceSnapshot -Baseline $a -Current $b
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]$Baseline,
        [Parameter(Mandatory)]$Current
    )

    $spanMin = [math]::Round(($Current.CapturedAt - $Baseline.CapturedAt).TotalMinutes, 1)

    $volDelta = @()
    foreach ($c in $Current.Volumes) {
        $b = $Baseline.Volumes | Where-Object { $_.Name -eq $c.Name }
        if (-not $b) { continue }
        $volDelta += [pscustomobject]@{
            Volume     = $c.Name
            FreeGBFrom = $b.FreeGB
            FreeGBTo   = $c.FreeGB
            DeltaGB    = [math]::Round($c.FreeGB - $b.FreeGB, 2)
        }
    }

    $binDelta = @()
    foreach ($c in $Current.RecycleBin) {
        $b = $Baseline.RecycleBin | Where-Object { $_.Volume -eq $c.Volume }
        if (-not $b) { continue }
        $binDelta += [pscustomobject]@{
            Volume      = $c.Volume
            ItemsFrom   = $b.Items
            ItemsTo     = $c.Items
            DeltaItems  = $c.Items - $b.Items
            MBFrom      = [math]::Round($b.Bytes / 1MB, 2)
            MBTo        = [math]::Round($c.Bytes / 1MB, 2)
            DeltaMB     = [math]::Round(($c.Bytes - $b.Bytes) / 1MB, 2)
        }
    }

    $hotDelta = @()
    foreach ($c in $Current.Hotspots) {
        $b = $Baseline.Hotspots | Where-Object { $_.Path -eq $c.Path }
        if (-not $b) { continue }
        $hotDelta += [pscustomobject]@{
            Path      = $c.Path
            MBFrom    = [math]::Round($b.Bytes / 1MB, 2)
            MBTo      = [math]::Round($c.Bytes / 1MB, 2)
            DeltaMB   = [math]::Round(($c.Bytes - $b.Bytes) / 1MB, 2)
            Files     = $c.Files
            Truncated = $c.Truncated
        }
    }

    return [pscustomobject]@{
        SpanMinutes   = $spanMin
        VolumeDelta   = $volDelta | Sort-Object DeltaGB
        RecycleDelta  = $binDelta
        HotspotDelta  = $hotDelta | Sort-Object DeltaMB -Descending
    }
}