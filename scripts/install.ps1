# Copyright 2026 The Gitea Authors. All rights reserved.
# SPDX-License-Identifier: MIT
#
# install.ps1 downloads bh.exe for this system from the BranchSpire CLI releases, verifies its
# SHA-256 checksum, installs it and adds its directory to the user's PATH.
#
#   irm https://raw.githubusercontent.com/aayushpokhrel49/branchspire-cli/main/scripts/install.ps1 | iex
#   $env:GITEA_CLI_VERSION = "nightly"; irm https://raw.githubusercontent.com/aayushpokhrel49/branchspire-cli/main/scripts/install.ps1 | iex
#
# Environment variables:
#   GITEA_CLI_VERSION       version to install, such as 1.0.0, or nightly for the latest build of
#                           the main branch (default: the latest release)
#   GITEA_CLI_INSTALL_DIR   directory to install bh.exe into (default: %LOCALAPPDATA%\Programs\branchspire-cli)
#   GITEA_CLI_DOWNLOAD_URL  base URL of the release files (default: https://github.com/aayushpokhrel49/branchspire-cli/releases/download)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'

$customDownloadUrl = $env:GITEA_CLI_DOWNLOAD_URL
$downloadUrl = if ($customDownloadUrl) { $customDownloadUrl.TrimEnd('/') } else { 'https://github.com/aayushpokhrel49/branchspire-cli/releases/download' }
$installDir = if ($env:GITEA_CLI_INSTALL_DIR) { $env:GITEA_CLI_INSTALL_DIR } else { Join-Path $env:LOCALAPPDATA 'Programs\branchspire-cli' }

$version = $env:GITEA_CLI_VERSION
if (-not $version) {
    try {
        $releasePage = Invoke-WebRequest -UseBasicParsing -Uri 'https://github.com/aayushpokhrel49/branchspire-cli/releases/latest'
        if ($releasePage.Content -match '<meta property="og:url" content="[^"]*/releases/tag/(?:v)?([^"/]+)"') {
            $version = $Matches[1]
        }
    } catch {
        $version = $null
    }
    if (-not $version) { throw "cannot read the latest release; set GITEA_CLI_VERSION" }
}
$version = $version -replace '^v', ''
# Nightly builds of the main branch are published as version main-nightly.
if ($version -eq 'nightly') { $version = 'main-nightly' }
$releaseDir = $version
# GitHub release tags carry a v prefix; nightly releases use the branch tag itself.
if (-not $customDownloadUrl -and $version -ne 'main-nightly') { $releaseDir = "v$version" }

$arch = switch ($env:PROCESSOR_ARCHITECTURE) {
    'AMD64' { 'amd64' }
    'ARM64' { 'arm64' }
    default { throw "unsupported architecture $($env:PROCESSOR_ARCHITECTURE); download bh from $downloadUrl" }
}
$file = "branchspire-cli-$version-windows-$arch.exe"
$work = Join-Path ([IO.Path]::GetTempPath()) ([IO.Path]::GetRandomFileName())
New-Item -ItemType Directory -Path $work | Out-Null
try {
    Write-Host "Downloading bh $version ($file)"
    $binary = Join-Path $work $file
    Invoke-WebRequest -UseBasicParsing -Uri "$downloadUrl/$releaseDir/$file" -OutFile $binary
    $checksums = Join-Path $work 'checksums.txt'
    Invoke-WebRequest -UseBasicParsing -Uri "$downloadUrl/$releaseDir/checksums.txt" -OutFile $checksums
    $checksumLine = Get-Content $checksums | Where-Object { ($_ -split '\s+')[1] -eq $file } | Select-Object -First 1
    if (-not $checksumLine) { throw "checksums.txt does not list $file" }
    $expected = ($checksumLine -split '\s+')[0]
    if ((Get-FileHash -Algorithm SHA256 $binary).Hash -ne $expected.ToUpperInvariant()) {
        throw "checksum mismatch for $file; not installing"
    }
    New-Item -ItemType Directory -Force -Path $installDir | Out-Null
    Move-Item -Force $binary (Join-Path $installDir 'bh.exe')
} finally {
    Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
Write-Host "Installed bh $version to $(Join-Path $installDir 'bh.exe')"

$userPath = [Environment]::GetEnvironmentVariable('Path', 'User')
if (($userPath -split ';') -notcontains $installDir) {
    [Environment]::SetEnvironmentVariable('Path', ($(if ($userPath) { "$userPath;" } else { '' }) + $installDir), 'User')
    $env:Path = "$env:Path;$installDir"
    Write-Host "Added $installDir to your PATH; open a new terminal to run bh"
}
