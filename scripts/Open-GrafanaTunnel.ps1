[CmdletBinding()]
param()

$lab = Join-Path $env:LOCALAPPDATA 'VpnFirewallLab'
$key = Join-Path $lab 'lab_ed25519'
$knownHosts = Join-Path $lab 'known_hosts'

Write-Host 'Open http://127.0.0.1:13000/d/linux-pos-overview while this terminal is running.'
& ssh.exe -N -L '127.0.0.1:13000:127.0.0.1:3000' -p 22701 -i $key `
    -o "UserKnownHostsFile=$knownHosts" -o StrictHostKeyChecking=yes -o BatchMode=yes `
    -o ExitOnForwardFailure=yes -o ConnectTimeout=5 -o ServerAliveInterval=15 ubuntu@127.0.0.1
if ($LASTEXITCODE -ne 0) {
    throw "Grafana SSH tunnel exited with code $LASTEXITCODE."
}
