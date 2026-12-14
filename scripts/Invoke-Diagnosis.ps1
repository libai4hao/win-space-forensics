<#
.SYNOPSIS
    一键诊断入口：不需要手动 Import-Module。
.EXAMPLE
    .\scripts\Invoke-Diagnosis.ps1 -Volume C -Seconds 90 -ReportPath .\report.md
.EXAMPLE
    .\scripts\Invoke-Diagnosis.ps1 -Volume C -AuditPath "$env:USERPROFILE\.someapp" -ReportPath .\report.md
#>
[CmdletBinding()]
param(
    [string]$Volume = 'C',
    [int]$Seconds = 90,
    [string[]]$AuditPath,
    [string]$ReportPath
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
Import-Module (Join-Path $root 'src\WinSpaceForensics\WinSpaceForensics.psd1') -Force

$r = Invoke-SpaceDiagnosis -Volume $Volume -Seconds $Seconds -AuditPath $AuditPath -ReportPath $ReportPath

Write-Host ''
Write-Host ("结论等级：{0}" -f $r.Level) -ForegroundColor ([ConsoleColor]::Yellow)
$r.Findings | Format-Table Level, Rule, Finding -Auto -Wrap
$r.Drain | Select-Object Volume, SpanMinutes, RateMBPerMinute, RateGBPerDay, RecycleDeltaMB, RecycleDeltaItems, MinutesUntilFull | Format-List

if (-not $ReportPath) {
    Write-Host '提示：加 -ReportPath .\report.md 可导出 Markdown 报告。'
}