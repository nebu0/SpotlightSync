<#
.SYNOPSIS
    Entry point of the 'spotlight' command and of the scheduled task. Run 'spotlight help' for usage.
#>
#Requires -Version 5.1
Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'

# The WinRT APIs used here are only available in Windows PowerShell.
if ($PSVersionTable.PSEdition -ne 'Desktop') {
    $windowsPowerShell = Join-Path ([string] $env:SystemRoot) 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $windowsPowerShell)) {
        [Console]::Error.WriteLine('error: Windows PowerShell 5.1 (powershell.exe) is required.')
        exit 3
    }
    & $windowsPowerShell -NoLogo -NoProfile -ExecutionPolicy Bypass -File $PSCommandPath @args
    exit $LASTEXITCODE
}

[Threading.Thread]::CurrentThread.CurrentUICulture = 'en-US'
$previousEncoding = [Console]::OutputEncoding
try {
    if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false }
    Import-Module (Join-Path $PSScriptRoot 'SpotlightSync.psd1') -Force
    $code = Invoke-SpotlightCli -Arguments $args
} finally {
    if ([Console]::OutputEncoding.CodePage -ne $previousEncoding.CodePage) { [Console]::OutputEncoding = $previousEncoding }
}
exit $code
