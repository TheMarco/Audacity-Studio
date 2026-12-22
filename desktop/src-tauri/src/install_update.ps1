# SPDX-License-Identifier: GPL-3.0-or-later
$ErrorActionPreference = 'Stop'
$installer = $env:STUDIO_INSTALLER
try {
    $parent = Get-Process -Id ([int]$env:STUDIO_PARENT) -ErrorAction SilentlyContinue
    if ($parent -and !$parent.WaitForExit(60000)) { throw 'Application still running' }
    # Never let a silent installer close another editor session.
    if (Get-Process -Name $env:STUDIO_APP_NAME -ErrorAction SilentlyContinue) { throw 'Another session is open' }
    if ((Get-FileHash -LiteralPath $installer -Algorithm SHA256).Hash -ne $env:STUDIO_HASH) { throw 'Update changed' }
    if ($installer.EndsWith('.msi')) {
        $msi = Join-Path $env:SystemRoot 'System32\msiexec.exe'
        $process = Start-Process -Wait -PassThru -FilePath $msi -ArgumentList @('/i', ('"' + $installer + '"'), '/passive', '/norestart')
    } else {
        $process = Start-Process -Wait -PassThru -FilePath $installer -ArgumentList @('/S', '/UPDATE')
    }
    exit $process.ExitCode
} finally {
    Remove-Item -LiteralPath $installer -Force
    [System.IO.Directory]::Delete((Split-Path -Parent $installer))
}
