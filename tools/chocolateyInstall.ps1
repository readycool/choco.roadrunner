$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.4.0/roadrunner-3.4.0-windows-amd64.zip'
  checksum64     = 'ce614b9281fc2b3d678c0148559e0dc4e379a91fbb80169e19e324d7302cfd922100c78edbe0d869f6db8a7e1a18fabf2311354dfc7a1063443303945c348c06'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
