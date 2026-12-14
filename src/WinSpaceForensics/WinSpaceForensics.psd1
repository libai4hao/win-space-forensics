@{
    RootModule        = 'WinSpaceForensics.psm1'
    ModuleVersion     = '0.1.1'
    GUID              = 'a3f1c9d2-5b64-4e18-9c07-2d8a6b1f4e55'
    Author            = 'libai4hao'
    Description       = 'Windows 磁盘空间取证与治理：定位"谁在吃盘"、把删除动作归属到进程、并提供可回滚的止血手段。'
    PowerShellVersion = '5.1'
    CompatiblePSEditions = @('Desktop', 'Core')
    FunctionsToExport = @(
        'Get-SpaceSnapshot'
        'Compare-SpaceSnapshot'
        'Watch-SpaceDrain'
        'Get-RecycleBinDetail'
        'Clear-RecycleBinFast'
        'Start-DeleteAudit'
        'Install-RecycleGuard'
        'Invoke-SpaceDiagnosis'
    )
    CmdletsToExport   = @()
    VariablesToExport = @()
    AliasesToExport   = @()
    PrivateData       = @{
        PSData = @{
            Tags       = @('Windows', 'DiskSpace', 'Forensics', 'Audit', 'RecycleBin')
            ProjectUri = 'https://github.com/libai4hao/win-space-forensics'
        }
    }
}