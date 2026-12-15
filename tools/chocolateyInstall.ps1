$packageArgs = @{
  packageName    = "$env:ChocolateyPackageName"
  unzipLocation  = "$(Split-Path -parent $MyInvocation.MyCommand.Definition)"
  url64bit       = 'https://github.com/roadrunner-server/roadrunner/releases/download/v3.5.0/roadrunner-3.5.0-windows-amd64.zip'
  checksum64     = 'a32927c541b1f789ada5db0fde554f2558c7f2f032e94a98d1881063fff2ec29754cd681f325d9759787dbd5f6d1f6761cbd77692cb8c4f2d943d3e8e3741e6f'
  checksumType64 = 'sha512'
}

Install-ChocolateyZipPackage @packageArgs
