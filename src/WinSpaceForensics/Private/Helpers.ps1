function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} B' -f $Bytes)
}

function Test-IsAdmin {
    $id = [Security.Principal.WindowsIdentity]::GetCurrent()
    $p = New-Object Security.Principal.WindowsPrincipal($id)
    return $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Get-RecycleBinPath {
    param([string]$Volume = 'C')
    $sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
    return (Join-Path ($Volume.TrimEnd(':', '\') + ':\$Recycle.Bin') $sid)
}

<#
    单路径体积统计。用 robocopy /L 的汇总行取总量：比逐文件枚举快得多，也不受个别
    无权限子目录影响。超过时间预算时杀掉进程，返回部分结果并标记 Truncated。
#>
function Get-PathSize {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$MaxSeconds = 20
    )

    $result = [pscustomobject]@{
        Path      = $Path
        Bytes     = [int64]0
        Files     = 0
        Truncated = $false
        Exists    = $false
    }

    if (-not (Test-Path -LiteralPath $Path)) { return $result }
    $result.Exists = $true

    $probe = Join-Path $env:TEMP '__winsf_size_probe'
    $outFile = Join-Path $env:TEMP ("winsf-size-{0}.txt" -f ([guid]::NewGuid().ToString('N')))

    try {
        $p = Start-Process -FilePath 'robocopy.exe' `
            -ArgumentList @($Path, $probe, '/L', '/E', '/BYTES', '/NFL', '/NDL', '/NJH', '/NP', '/R:0', '/W:0') `
            -NoNewWindow -PassThru -RedirectStandardOutput $outFile

        if (-not $p.WaitForExit($MaxSeconds * 1000)) {
            try { $p.Kill() } catch { }
            $result.Truncated = $true
        }

        if (Test-Path -LiteralPath $outFile) {
            $text = Get-Content -LiteralPath $outFile -Raw -ErrorAction SilentlyContinue
            $mb = [regex]::Match($text, '(?m)^\s*(?:Bytes|字节)\s*:\s*([\d\.,]+)')
            if ($mb.Success) {
                $raw = $mb.Groups[1].Value -replace '[,\.]', ''
                $result.Bytes = [int64]$raw
            }
            $mf = [regex]::Match($text, '(?m)^\s*(?:Files|文件)\s*:\s*([\d\.,]+)')
            if ($mf.Success) {
                $raw = $mf.Groups[1].Value -replace '[,\.]', ''
                $result.Files = [int]$raw
            }
        }
    }
    catch {
        $result.Truncated = $true
    }
    finally {
        if (Test-Path -LiteralPath $outFile) { Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue }
    }

    return $result
}

function ConvertFrom-FileTimeUtc {
    param([int64]$FileTime)
    if ($FileTime -le 0) { return $null }
    try { return [datetime]::FromFileTimeUtc($FileTime).ToLocalTime() } catch { return $null }
}

<#
    解析回收站 $I 记录：偏移 16 = FILETIME 删除时间，偏移 24 = 文件大小(64 位)，偏移 28 = UTF-16 原始路径。
    这是 Windows Vista 之后 $I 的固定布局，不同语言版本一致。
#>
function Read-RecycleBinRecord {
    param([Parameter(Mandatory)][string]$IPath)

    $rec = [pscustomobject]@{
        RecordPath   = $IPath
        DeletedAt    = $null
        SizeBytes    = [int64]0
        OriginalPath = ''
    }

    try {
        $bytes = [IO.File]::ReadAllBytes($IPath)
        if ($bytes.Length -lt 28) { return $rec }

        $version = [BitConverter]::ToInt64($bytes, 0)
        $rec.SizeBytes = [BitConverter]::ToInt64($bytes, 8)
        $rec.DeletedAt = ConvertFrom-FileTimeUtc ([BitConverter]::ToInt64($bytes, 16))

        # v2 记录（Win10+）路径仍是 UTF-16LE，从偏移 28 开始到第一个 \0\0
        $pathBytes = $bytes[28..($bytes.Length - 1)]
        $sb = New-Object System.Text.StringBuilder
        for ($i = 0; $i -lt ($pathBytes.Length - 1); $i += 2) {
            $ch = [BitConverter]::ToUInt16($pathBytes, $i)
            if ($ch -eq 0) { break }
            [void]$sb.Append([char]$ch)
        }
        $rec.OriginalPath = $sb.ToString()
    }
    catch {
        $rec.OriginalPath = "<unreadable: $($_.Exception.Message)>"
    }

    return $rec
}

<#
    取原始路径的前 N 层作为"归属"标签，用于聚合。
#>
function Get-PathOwner {
    param([string]$Path, [int]$Levels = 3)
    if ([string]::IsNullOrWhiteSpace($Path)) { return '<unknown>' }
    $parts = $Path.Trim('\') -split '\\'
    if ($parts.Count -le $Levels) { return ($parts -join '\') }
    return (($parts[0..($Levels - 1)]) -join '\')
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}