$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.3.0/roadrunner-3.3.0-windows-amd64.zip'
  checksum64     = '1604ce2d111e0ed55575353e99df8ed7a2b8e217d9e8af3ef8c0e1ebf9aaddf72adf090fa41501d628348e54e7c56115871479b9a2092ac118d259094f6a1d4a'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
