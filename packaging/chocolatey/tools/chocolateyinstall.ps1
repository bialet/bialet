# Chocolatey install script for Bialet.
#
# Rendered by scripts/render-packaging.sh, which substitutes __VERSION__ and
# __SHA256__ before `choco pack`. The version is baked into the URL instead of
# read from $env:ChocolateyPackageVersion: Chocolatey's guidelines prefer a
# fixed, immutable URL, and it makes the shim independent of how the package was
# invoked.
#
# Install-ChocolateyZipPackage is what makes `bialet` reachable: it extracts the
# zip into the package's tools directory, shims every executable it finds, and
# records the file list so `choco uninstall bialet` removes it again.
$ErrorActionPreference = 'Stop'

$toolsDir = Split-Path -Parent $MyInvocation.MyCommand.Definition
$version = '__VERSION__'

$packageArgs = @{
  packageName    = $env:ChocolateyPackageName
  unzipLocation  = $toolsDir
  fileType       = 'zip'
  url64bit       = "https://github.com/bialet/bialet/releases/download/v$version/bialet-v$version-windows-x86_64.zip"
  checksum64     = '__SHA256__'
  checksumType64 = 'sha256'
}

Install-ChocolateyZipPackage @packageArgs
