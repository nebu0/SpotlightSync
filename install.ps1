# Installs the latest SpotlightSync release for the current user:
#   irm https://github.com/nebu0/SpotlightSync/releases/latest/download/install.ps1 | iex
# ASCII only and no BOM: irm decodes this file as plain text.
& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'
    $repository = 'https://github.com/nebu0/SpotlightSync'
    $temp = Join-Path ([IO.Path]::GetTempPath()) ('SpotlightSync-' + [guid]::NewGuid().ToString('N'))
    $protocol = [Net.ServicePointManager]::SecurityProtocol
    try {
        # Older Windows PowerShell setups default to TLS 1.0, which GitHub refuses.
        [Net.ServicePointManager]::SecurityProtocol = $protocol -bor [Net.SecurityProtocolType]::Tls12
        'Downloading SpotlightSync...'
        New-Item -ItemType Directory -Path $temp | Out-Null
        Invoke-WebRequest -Uri "$repository/releases/latest/download/SpotlightSync.zip" -OutFile "$temp\SpotlightSync.zip" -UseBasicParsing
        Expand-Archive -LiteralPath "$temp\SpotlightSync.zip" -DestinationPath $temp
        $powershell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
        $arguments = "-NoLogo -NoProfile -ExecutionPolicy Bypass -File `"$temp\SpotlightSync\spotlight.ps1`" install"
        Start-Process -FilePath $powershell -ArgumentList $arguments -Wait -NoNewWindow
    } catch {
        [Console]::Error.WriteLine("error: SpotlightSync could not be installed: $($_.Exception.Message)")
        [Console]::Error.WriteLine("hint: Download SpotlightSync.zip from $repository/releases/latest, extract it and run Install.cmd.")
    } finally {
        [Net.ServicePointManager]::SecurityProtocol = $protocol
        Remove-Item -LiteralPath $temp -Recurse -Force -ErrorAction SilentlyContinue
    }
}
