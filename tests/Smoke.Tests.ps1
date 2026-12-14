# 冒烟测试：不依赖 Pester，直接用 pwsh 7 或 Windows PowerShell 5.1 运行。
#   pwsh -File .\tests\Smoke.Tests.ps1
#   powershell -File .\tests\Smoke.Tests.ps1
param(
    [string]$Volume = 'C',
    [switch]$SkipAudit
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$psd1 = Join-Path $root 'src\WinSpaceForensics\WinSpaceForensics.psd1'

$script:pass = 0
$script:fail = 0

function Assert-That {
    param([string]$Name, [scriptblock]$Condition)
    try {
        $ok = & $Condition
        if ($ok) {
            $script:pass++
            Write-Host ("  PASS  {0}" -f $Name) -ForegroundColor Green
        }
        else {
            $script:fail++
            Write-Host ("  FAIL  {0}" -f $Name) -ForegroundColor Red
        }
    }
    catch {
        $script:fail++
        Write-Host ("  FAIL  {0} -> {1}" -f $Name, $_.Exception.Message) -ForegroundColor Red
    }
}

Write-Host "PS $($PSVersionTable.PSVersion) / $([Environment]::OSVersion.VersionString)"

Import-Module $psd1 -Force

Write-Host "`n[模块]"
Assert-That '导出 8 个函数' { (Get-Command -Module WinSpaceForensics).Count -eq 8 }
Assert-That 'Get-SpaceSnapshot 可用' { (Get-Command Get-SpaceSnapshot) -ne $null }

Write-Host "`n[快照]"
$snap = Get-SpaceSnapshot -Volume $Volume -MaxSecondsPerPath 10
Assert-That '快照含卷信息' { $snap.Volumes.Count -ge 1 }
Assert-That '卷有可用空间字段' { $snap.Volumes[0].FreeGB -gt 0 }
Assert-That '回收站条目已采集' { $snap.RecycleBin.Count -ge 1 }

Write-Host "`n[对比]"
Start-Sleep -Seconds 2
$snap2 = Get-SpaceSnapshot -Volume $Volume -MaxSecondsPerPath 5
$diff = Compare-SpaceSnapshot -Baseline $snap -Current $snap2
Assert-That '对比返回时间跨度' { $diff.SpanMinutes -ge 0 }
Assert-That '对比返回回收站增量对象' { ($diff.RecycleDelta | Measure-Object).Count -ge 1 }

Write-Host "`n[回收站归属]"
$detail = Get-RecycleBinDetail -Volume $Volume -Top 5
Assert-That '能读到 $I 记录' { $detail.RecordCount -ge 0 }
Assert-That '归属聚合结构完整' {
    ($detail.TopOwners.Count -eq 0) -or ($detail.TopOwners[0].PSObject.Properties.Name -contains 'TotalMB')
}

Write-Host "`n[`$I 解析与体积统计（合成记录）]"
# 私有函数不在模块导出里，dot-source 进测试作用域
. (Join-Path $root 'src\WinSpaceForensics\Private\Helpers.ps1')
# 合成 v2 $I 记录：[0..7 ver=2][8..15 size][16..23 filetime][24..27 字符缓冲数][28.. UTF-16LE 路径]
$fakeBin = Join-Path $env:TEMP '__winsf_fakebin'
New-Item -ItemType Directory -Path $fakeBin -Force | Out-Null
$fakePath = 'C:\some\deleted\folder\big.tmpdir'
$fakeBytes = [int64]5368709120   # 5 GB，模拟被删文件夹
$chars = $fakePath.Length + 1    # 含结尾 null
$ms = New-Object System.IO.MemoryStream
$bw = New-Object System.IO.BinaryWriter($ms)
$bw.Write([int64]2)              # version
$bw.Write($fakeBytes)            # size @8
$bw.Write(([DateTime]::UtcNow).ToFileTimeUtc())  # filetime @16
$bw.Write([int32]$chars)         # path buffer @24
$bw.Write([Text.Encoding]::Unicode.GetBytes($fakePath))
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $fakeBin '$I0000001'), $ms.ToArray())
$bw.Close(); $ms.Close()

$fakeUsage = Get-RecycleBinUsage -BinPath $fakeBin
Assert-That '合成 $I 记录条目数 = 1' { $fakeUsage.Items -eq 1 }
Assert-That '合成 $I 体积取偏移 8 声明值' { $fakeUsage.Bytes -eq $fakeBytes }
$fakeRec = Read-RecycleBinRecord -IPath (Join-Path $fakeBin '$I0000001')
Assert-That '合成 $I 原始路径解析正确' { $fakeRec.OriginalPath -eq $fakePath }

# v1 记录（Win7/8 布局，路径在偏移 24）
$ms1 = New-Object System.IO.MemoryStream
$bw1 = New-Object System.IO.BinaryWriter($ms1)
$bw1.Write([int32]1)             # version（低 32 位）
$bw1.Write([int32]0)             # padding
$bw1.Write([int64]12345)         # size @8
$bw1.Write(([DateTime]::UtcNow).ToFileTimeUtc())  # filetime @16
$bw1.Write([Text.Encoding]::Unicode.GetBytes('C:\old-style\path.txt'))
$bw1.Flush()
[IO.File]::WriteAllBytes((Join-Path $fakeBin '$I0000002'), $ms1.ToArray())
$bw1.Close(); $ms1.Close()
$v1Rec = Read-RecycleBinRecord -IPath (Join-Path $fakeBin '$I0000002')
Assert-That 'v1 $I 记录路径偏移 24 解析正确' { $v1Rec.OriginalPath -eq 'C:\old-style\path.txt' }
Assert-That 'v1 $I 记录大小解析正确' { $v1Rec.SizeBytes -eq 12345 }

Remove-Item -LiteralPath $fakeBin -Recurse -Force -ErrorAction SilentlyContinue

Write-Host "`n[速率采样]"
$drain = Watch-SpaceDrain -Seconds 10 -Interval 5 -Volume $Volume
Assert-That '采样点数 >= 2' { $drain.Samples -ge 2 }
Assert-That '速率字段是数值' { $drain.RateMBPerMinute -is [double] -or $drain.RateMBPerMinute -is [int] -or $drain.RateMBPerMinute -is [decimal] }

if (-not $SkipAudit) {
    Write-Host "`n[删除归属取证]"
    $isAdmin = (New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    if ($isAdmin) {
        $probe = Join-Path $env:TEMP '__winsf_audit_probe'
        if (-not (Test-Path -LiteralPath $probe)) { New-Item -ItemType Directory -Path $probe -Force | Out-Null }
        'x' | Out-File -LiteralPath (Join-Path $probe 'a.txt') -Encoding ascii
        $audit = Start-DeleteAudit -Path $probe -Seconds 15
        Assert-That '取证会回滚 SACL' {
            # 跨版本读回 SACL：5.1 实例方法 / 7.x FileSystemAclExtensions 静态扩展
            $di = [IO.DirectoryInfo]::new($probe)
            if ($di | Get-Member -Name GetAccessControl) {
                $acl = $di.GetAccessControl('Audit')
            }
            else {
                $acl = [IO.FileSystemAclExtensions]::GetAccessControl($di, [Security.AccessControl.AccessControlSections]::Audit)
            }
            @($acl.GetAuditRules($true, $true, [Security.Principal.NTAccount])).Count -eq 0
        }
        Remove-Item -LiteralPath $probe -Recurse -Force -ErrorAction SilentlyContinue
    }
    else {
        Write-Host '  跳过：需要管理员权限' -ForegroundColor Yellow
    }
}

Write-Host ("`n结果：PASS {0} / FAIL {1}" -f $script:pass, $script:fail)
if ($script:fail -gt 0) { exit 1 }
exit 0