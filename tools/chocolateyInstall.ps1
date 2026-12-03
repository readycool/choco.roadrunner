$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.3.2/roadrunner-3.3.2-windows-amd64.zip'
  checksum64     = '387ed2d73a7f11e8fff650de23bc5c21dd3ad1c5e34f3f0d9dc5fd7e5deb51a7782ad4e22ab42e57e3414fa05d89206aed6759ef36ccfd5835acd920696bec9e'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
