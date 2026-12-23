# Installs the host as a Windows service with the commands of docs/cli.md (Windows service) and checks that it starts,
# keeps its keys out of the Event Log, stops with the right code when its port is taken, and is removed without a trace. A
# start at boot is left out: that takes a reboot.
#
# Usage, from a prompt opened as administrator: packaging/test/service_test.ps1 <holebridge.exe>
# It stops at once on a computer that has a service named HoleBridge already.
param([Parameter(Mandatory)][string]$Binary)
$ErrorActionPreference = 'Stop'

function Fail($why) { throw "service_test: FAIL: $why" }
function Ok($what) { Write-Output "service_test: ok: $what" }
function Within($seconds, $what, [scriptblock]$check) {
  $end = (Get-Date).AddSeconds($seconds)
  while (-not (& $check)) {
    if ((Get-Date) -gt $end) { Fail $what }
    Start-Sleep -Milliseconds 500
  }
}
# Runs the host's command and gives back its output. It fails when the command does.
function Host-Command {
  $output = & $exe --config $config @args 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0) { Fail "holebridge $($args[0]) ended with ${LASTEXITCODE}: $output" }
  $output
}
function Status { (Get-Service HoleBridge -ErrorAction SilentlyContinue).Status }
function Events { Get-WinEvent -FilterHashtable @{ LogName = 'Application'; ProviderName = 'HoleBridge'; StartTime = $began } -ErrorAction SilentlyContinue }
function EventText { (Events | ForEach-Object { $_.Properties.Value }) -join "`n" }

if (Status) { Fail 'a service named HoleBridge exists, so nothing was changed' }
$began = Get-Date
$work = Join-Path ([IO.Path]::GetTempPath()) "holebridge-service-$PID"
New-Item -ItemType Directory $work | Out-Null
$exe = "$work\holebridge.exe"
$config = "$work\cfg"
Copy-Item $Binary $exe
$listener = $null
try {
  Host-Command service add web 127.0.0.1:8080 | Out-Null
  Host-Command service-install | Out-Null
  $service = Get-CimInstance Win32_Service -Filter "Name='HoleBridge'"
  if ($service.StartMode -ne 'Auto' -or $service.StartName -ne 'LocalSystem') { Fail "it is set to $($service.StartMode) as $($service.StartName)" }
  & $exe --config $config service-install 2>&1 | Out-Null
  if ($LASTEXITCODE -eq 0) { Fail 'a second service-install did not fail' }
  Ok 'service-install sets it to start at boot, once'

  Start-Service HoleBridge
  Within 60 'the host did not start listening' { (EventText) -match 'msg=listening' }
  if ((Host-Command status) -notmatch '(?m)^web ') { Fail 'status does not show the service' }
  Ok 'the service runs, listens and answers status'

  $appKey = (Get-Content "$config\app.key" -Raw).Trim()
  $key = (Get-Content "$config\host.json" -Raw | ConvertFrom-Json).key
  if (-not $appKey -or -not $key) { Fail 'the keys could not be read' }
  $text = EventText
  foreach ($secret in $appKey, $key, ($key -replace '-', '')) {
    if ($text.Contains($secret)) { Fail 'the Event Log holds a key' }
  }
  Ok 'the Event Log holds the host''s log and no key'

  Stop-Service HoleBridge
  Within 30 'the host did not stop' { (Status) -eq 'Stopped' }
  if ((Get-CimInstance Win32_Service -Filter "Name='HoleBridge'").ExitCode -ne 0) { Fail 'a normal stop left an error code' }
  Ok 'it stops cleanly'

  $listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Any, 27421)
  $listener.ExclusiveAddressUse = $true
  $listener.Start()
  Start-Service HoleBridge -ErrorAction SilentlyContinue
  Within 60 'the host did not stop with its port taken' { (Status) -eq 'Stopped' }
  $service = Get-CimInstance Win32_Service -Filter "Name='HoleBridge'"
  if ($service.ExitCode -ne 1066 -or $service.ServiceSpecificExitCode -ne 1) { Fail "it stopped with $($service.ExitCode) and $($service.ServiceSpecificExitCode), want 1066 and 1" }
  Within 10 'the Event Log does not say that the port is taken' { (EventText) -match 'HB-LAN-PORT-IN-USE' }
  $listener.Stop()
  Ok 'with its port taken it stops with an error that says so'

  Start-Service HoleBridge
  Host-Command service-uninstall | Out-Null
  if (Status) { Fail 'the service is still there' }
  if (Test-Path HKLM:\SYSTEM\CurrentControlSet\Services\EventLog\Application\HoleBridge) { Fail 'the Event Log source is still there' }
  Ok 'service-uninstall removes it while it runs'
} finally {
  if ($listener) { $listener.Stop() }
  if (Status) {
    Stop-Service HoleBridge -Force -ErrorAction SilentlyContinue
    & $exe --config $config service-uninstall 2>&1 | Out-Null
  }
  Remove-Item -Recurse -Force $work -ErrorAction SilentlyContinue
}
