# WinSpaceForensics - 磁盘空间取证与治理模块
# 设计原则：所有函数只读优先、可回滚；任何修改系统状态的动作都要显式确认或提供回滚。

$privateFiles = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Private') -Filter '*.ps1' -ErrorAction SilentlyContinue)
$publicFiles = @(Get-ChildItem -Path (Join-Path $PSScriptRoot 'Public') -Filter '*.ps1' -ErrorAction SilentlyContinue)

foreach ($file in $privateFiles) { . $file.FullName }
foreach ($file in $publicFiles) { . $file.FullName }

Export-ModuleMember -Function @(
    'Get-SpaceSnapshot'
    'Compare-SpaceSnapshot'
    'Watch-SpaceDrain'
    'Get-RecycleBinDetail'
    'Clear-RecycleBinFast'
    'Start-DeleteAudit'
    'Install-RecycleGuard'
    'Invoke-SpaceDiagnosis'
)