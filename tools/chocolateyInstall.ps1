$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.3.1/roadrunner-3.3.1-windows-amd64.zip'
  checksum64     = '54f14d6d27dbabd16ba0526cbb41272db57638a7393187f6ad8973f511c45a64beab0fca8f353afcea875561c26b44307e4a4813961ad885ec42502de3ec64a2'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
