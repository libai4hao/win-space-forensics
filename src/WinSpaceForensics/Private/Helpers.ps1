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
    回收站体积/条目数的权威算法：以 $I 记录偏移 8 声明的大小求和。
    不能用顶层 Get-ChildItem 的 Length：被删文件夹（$R... 是目录）没有 Length，
    其内容完全不递归，体积会被严重低估——而这个工具的典型案例（.tmpdir、~RF*.TMP）
    恰恰以文件夹形态躺在回收站里。$I 文件本身只有几百字节，O(n) 读取远快于递归，
    且与 Get-RecycleBinDetail 的 TotalMB 天然一致。
    注意：其他 SID 的回收站子目录需要提权才能读，这里只管当前用户自己的。
#>
function Get-RecycleBinUsage {
    param([Parameter(Mandatory)][string]$BinPath)

    $usage = [pscustomobject]@{
        Items      = 0
        Bytes      = [int64]0
        RecordCount = 0
    }
    if (-not (Test-Path -LiteralPath $BinPath)) { return $usage }

    $iFiles = @(Get-ChildItem -LiteralPath $BinPath -Force -File -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like '$I*' })
    $usage.RecordCount = $iFiles.Count

    # 只读偏移 8 的 Int64：不走 Read-RecycleBinRecord 的完整解析（FileTime 转换、路径解码
    # 占 90% 耗时），28k 条记录时单次扫描 25s -> 3s，Watch-SpaceDrain 的采样节奏才撑得住
    foreach ($f in $iFiles) {
        try {
            $bytes = [IO.File]::ReadAllBytes($f.FullName)
            if ($bytes.Length -ge 16) {
                $size = [BitConverter]::ToInt64($bytes, 8)
                if ($size -gt 0) { $usage.Bytes += $size }
            }
        }
        catch { }
    }

    # 条目数按 $I 计：$R 是 $I 的数据配对，desktop.ini 是系统文件，都不该双倍计入
    $usage.Items = $iFiles.Count
    return $usage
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
    解析回收站 $I 记录。两种布局：
      v1（Win Vista~8.1）：偏移 0 = Int32 版本号(1)，8 = 大小(64 位)，16 = FILETIME，24 = UTF-16 原始路径；
      v2（Win10+，本机实测）：24 = 路径字符缓冲长度（含结尾 null），28 = UTF-16 原始路径。
    版本号取低 32 位判断，v1 记录总长固定 244 字节、v2 为变长。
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
        if ($bytes.Length -lt 24) { return $rec }

        $version = [BitConverter]::ToInt32($bytes, 0)
        $rec.SizeBytes = [BitConverter]::ToInt64($bytes, 8)
        $rec.DeletedAt = ConvertFrom-FileTimeUtc ([BitConverter]::ToInt64($bytes, 16))

        $pathOffset = 28
        if ($version -eq 1) { $pathOffset = 24 }

        if ($bytes.Length -le $pathOffset) { return $rec }
        $pathBytes = $bytes[$pathOffset..($bytes.Length - 1)]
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

<#
    SACL（Audit 节）读写的跨版本适配：需要 SeSecurityPrivilege（提权）。
      PowerShell 5.1 (.NET Framework)：DirectoryInfo 实例方法 GetAccessControl/SetAccessControl；
      PowerShell 7.x (.NET Core)：实例方法不存在，必须走 FileSystemAclExtensions 静态扩展。
    用实例方法探测版本差异，调用方无需关心当前跑在哪个版本。
#>
function Get-WinsfDirectoryAuditAcl {
    param([Parameter(Mandatory)][IO.DirectoryInfo]$Directory)
    if ($Directory | Get-Member -Name GetAccessControl) {
        return $Directory.GetAccessControl('Audit')
    }
    return [IO.FileSystemAclExtensions]::GetAccessControl(
        $Directory, [Security.AccessControl.AccessControlSections]::Audit)
}

function Set-WinsfDirectoryAuditAcl {
    param(
        [Parameter(Mandatory)][IO.DirectoryInfo]$Directory,
        [Parameter(Mandatory)]$Acl
    )
    if ($Directory | Get-Member -Name SetAccessControl) {
        $Directory.SetAccessControl($Acl)
    }
    else {
        [IO.FileSystemAclExtensions]::SetAccessControl($Directory, $Acl)
    }
}

function Write-Section {
    param([string]$Text)
    Write-Host ''
    Write-Host "== $Text" -ForegroundColor Cyan
}