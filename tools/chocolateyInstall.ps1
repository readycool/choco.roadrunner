$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.2.0/roadrunner-3.2.0-windows-amd64.zip'
  checksum64     = '6dac5434bfe3b58cc1da9fd9a4e1c0b1ef4fbe67fb4a32b6b7971803be430ce35958a83bc9c935a40e3a5dea817d41cc0cb5784533c236b5cb743074be8681fb'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
