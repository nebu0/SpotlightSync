@{
    RootModule           = 'SpotlightSync.psm1'
    ModuleVersion        = '4.2.1'
    GUID                 = '6c1f0d3e-8a52-4f4e-9b0c-2d7a5e3f9b41'
    Author               = 'Maxime Biedrzycki'
    Copyright            = '(c) 2026 Maxime Biedrzycki'
    Description          = 'Daily Windows Spotlight photos on the lock screen and the desktop.'
    PowerShellVersion    = '5.1'
    CompatiblePSEditions = @('Desktop')
    FunctionsToExport    = @('Invoke-SpotlightCli', 'Invoke-Spotlight', 'Get-SpotlightStatus', 'Install-Spotlight', 'Uninstall-Spotlight',
                             'Get-SpotlightMode', 'Set-SpotlightMode', 'Update-Spotlight', 'Get-SpotlightUpdateMode', 'Set-SpotlightUpdateMode')
    CmdletsToExport      = @()
    VariablesToExport    = @()
    AliasesToExport      = @()
    PrivateData          = @{
        PSData = @{
            Tags       = @('Windows', 'Spotlight', 'Wallpaper', 'LockScreen')
            ProjectUri = 'https://github.com/nebu0/SpotlightSync'
            LicenseUri = 'https://github.com/nebu0/SpotlightSync/blob/main/LICENSE'
        }
    }
}
