# Packages the Windows app that "flutter build windows --release" made in app/ as an MSI, for x64.
#
# Usage: packaging/desktop/windows.ps1 <version> <output directory>
#
# Needs WiX 5 (dotnet tool install --global wix --version 5.0.2) and Visual Studio, whose C++ runtime DLLs go beside the
# app, so that a computer without them can run it. The MSI is not signed: Windows warns before it runs one.
param([Parameter(Mandatory)][string]$Version, [Parameter(Mandatory)][string]$Out)
$ErrorActionPreference = 'Stop'

$root = Resolve-Path "$PSScriptRoot/../.."
$bundle = "$root/app/build/windows/x64/runner/Release"
if (-not (Test-Path "$bundle/holebridge.exe")) {
  throw "$bundle is missing: run flutter build windows --release in app/"
}
$vswhere = "${env:ProgramFiles(x86)}/Microsoft Visual Studio/Installer/vswhere.exe"
$vs = & $vswhere -latest -products * -property installationPath
$crt = Get-ChildItem "$vs/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT" -Directory | Sort-Object FullName | Select-Object -Last 1
if (-not $crt) { throw 'the Visual C++ runtime was not found' }
Copy-Item "$crt/msvcp140.dll", "$crt/vcruntime140.dll", "$crt/vcruntime140_1.dll" $bundle

New-Item -ItemType Directory -Force $Out | Out-Null
$msi = "$Out/holebridge-app-$Version-windows-x64.msi"
# An MSI version is three numbers, so a pre-release has the number of its release.
wix build "$PSScriptRoot/windows.wxs" -arch x64 -o $msi `
  -d "Version=$($Version -replace '-.*$', '')" -d "Bundle=$bundle" -d "Icon=$root/app/windows/runner/resources/app_icon.ico"
if ($LASTEXITCODE -ne 0) { throw "wix failed with $LASTEXITCODE" }
Write-Output "package-windows: wrote $msi"
