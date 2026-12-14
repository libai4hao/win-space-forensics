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
            $acl = [IO.DirectoryInfo]::new($probe).GetAccessControl('Audit')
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