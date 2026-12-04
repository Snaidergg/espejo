# Descarga las DLL de FFmpeg 8.1 (compilación LGPL de FFmpeg-Builds) en pc/Espejo.Receptor/ffmpeg
$ErrorActionPreference = 'Stop'
$destino = Join-Path $PSScriptRoot '..\Espejo.Receptor\ffmpeg'
$url = 'https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/download/latest/ffmpeg-n8.1-latest-win64-lgpl-shared-8.1.zip'
$tmp = Join-Path ([IO.Path]::GetTempPath()) ("espejo-ffmpeg-" + [guid]::NewGuid())
New-Item -ItemType Directory -Force $tmp | Out-Null
$zip = Join-Path $tmp 'ffmpeg.zip'
Write-Host "Descargando $url"
Invoke-WebRequest -Uri $url -OutFile $zip -UseBasicParsing
Expand-Archive $zip -DestinationPath $tmp
New-Item -ItemType Directory -Force $destino | Out-Null
Get-ChildItem $tmp -Recurse -Filter *.dll | Where-Object { $_.Directory.Name -eq 'bin' } | Copy-Item -Destination $destino -Force
Remove-Item $tmp -Recurse -Force
Get-ChildItem $destino | Select-Object Name, Length
