function Get-RecycleBinDetail {
    <#
    .SYNOPSIS
        解析回收站里的 $I 记录，回答"这些都是谁扔进来的、什么时候扔的"。
    .DESCRIPTION
        回收站被应用当垃圾通道时，体积只是表象；$I 记录里的原始路径和删除时间才能定归属。
        默认按原始路径前 3 层聚合，输出 Top N 归属与最近删除时间范围。
    .PARAMETER Volume
        盘符，默认 C。
    .PARAMETER Top
        输出前 N 个归属。
    .PARAMETER AggregateLevels
        原始路径聚合层级。
    .EXAMPLE
        Get-RecycleBinDetail -Volume C -Top 10
    #>
    [CmdletBinding()]
    param(
        [string]$Volume = 'C',
        [int]$Top = 10,
        [int]$AggregateLevels = 5
    )

    $bin = Get-RecycleBinPath -Volume $Volume
    if (-not (Test-Path -LiteralPath $bin)) {
        throw "找不到回收站目录：$bin"
    }

    $records = @()
    $iFiles = Get-ChildItem -LiteralPath $bin -Force -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '$I*' }

    foreach ($f in $iFiles) {
        $r = Read-RecycleBinRecord -IPath $f.FullName
        $owner = '<unreadable>'
        if ($r.OriginalPath -and $r.OriginalPath -notmatch '^<unreadable') {
            $owner = Get-PathOwner -Path $r.OriginalPath -Levels $AggregateLevels
        }
        $r | Add-Member -NotePropertyName Owner -NotePropertyValue $owner -Force
        $r | Add-Member -NotePropertyName FullPath -NotePropertyValue $f.FullName -Force
        $records += $r
    }

    $groups = $records |
        Group-Object Owner |
        ForEach-Object {
            $items = $_.Group
            $size = ($items | Measure-Object -Property SizeBytes -Sum).Sum
            if (-not $size) { $size = [int64]0 }
            [pscustomobject]@{
                Owner       = $_.Name
                Count       = $items.Count
                TotalMB     = [math]::Round($size / 1MB, 2)
                FirstDelete = ($items | Where-Object { $_.DeletedAt } | Sort-Object DeletedAt | Select-Object -First 1).DeletedAt
                LastDelete  = ($items | Where-Object { $_.DeletedAt } | Sort-Object DeletedAt -Descending | Select-Object -First 1).DeletedAt
                Sample      = ($items | Select-Object -First 1).OriginalPath
            }
        } |
        Sort-Object TotalMB -Descending

    return [pscustomobject]@{
        Volume       = $Volume.TrimEnd(':')
        BinPath      = $bin
        RecordCount  = $records.Count
        TotalMB      = [math]::Round((($records | Measure-Object SizeBytes -Sum).Sum) / 1MB, 2)
        TopOwners    = $groups | Select-Object -First $Top
        AllRecords   = $records
    }
}

function Clear-RecycleBinFast {
    <#
    .SYNOPSIS
        快速清空指定卷的回收站（robocopy 空目录 /MIR），比 Clear-RecycleBin 快一到两个数量级。
    .DESCRIPTION
        回收站里有几万个小条目时，Clear-RecycleBin 会长时间卡住甚至因持续新增而清不完。
        robocopy 空目录镜像可以稳定地在几十秒内清空。
    .EXAMPLE
        Clear-RecycleBinFast -Volume C -Confirm:$false
    #>
    [CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'High')]
    param(
        [string]$Volume = 'C'
    )

    $bin = Get-RecycleBinPath -Volume $Volume
    if (-not (Test-Path -LiteralPath $bin)) {
        Write-Warning "回收站目录不存在：$bin"
        return
    }

    $before = @(Get-ChildItem -LiteralPath $bin -Force -ErrorAction SilentlyContinue)
    $beforeBytes = ($before | Measure-Object -Property Length -Sum).Sum
    if (-not $beforeBytes) { $beforeBytes = [int64]0 }

    if (-not $PSCmdlet.ShouldProcess("$bin（$($before.Count) 条 / $(Format-Size $beforeBytes)）", '清空回收站')) {
        return
    }

    $empty = Join-Path $env:TEMP '__winsf_empty'
    if (-not (Test-Path -LiteralPath $empty)) {
        New-Item -ItemType Directory -Path $empty -Force | Out-Null
    }

    $sw = [Diagnostics.Stopwatch]::StartNew()
    robocopy $empty $bin /MIR /R:0 /W:0 /NFL /NDL /NJH /NJS /NP | Out-Null
    $sw.Stop()

    $after = @(Get-ChildItem -LiteralPath $bin -Force -ErrorAction SilentlyContinue)
    $afterBytes = ($after | Measure-Object -Property Length -Sum).Sum
    if (-not $afterBytes) { $afterBytes = [int64]0 }

    return [pscustomobject]@{
        Volume      = $Volume.TrimEnd(':')
        ItemsBefore = $before.Count
        ItemsAfter  = $after.Count
        MBFreed     = [math]::Round(($beforeBytes - $afterBytes) / 1MB, 2)
        Seconds     = [math]::Round($sw.Elapsed.TotalSeconds, 1)
    }
}