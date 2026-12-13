$ErrorActionPreference = "Stop"
Write-Host "step1"
$stateRoot = Join-Path $env:LOCALAPPDATA "LDPlayerROG"
Write-Host "stateRoot=$stateRoot"
$LogPath = Join-Path (Join-Path $stateRoot "logs") "x.log"
Write-Host "logpath=$LogPath"
. .\src\lib\05-logging.ps1
Initialize-Log -Path $LogPath -Quiet
Write-Host "initialized"
Write-Log -Level INFO -Message "hello"
Write-Host "logged"
