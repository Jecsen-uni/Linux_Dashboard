[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateSet('Checkout', 'Disk')]
    [string]$Scenario
)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$lab = Join-Path $env:LOCALAPPDATA 'VpnFirewallLab'
$sshOptions = @(
    '-i', (Join-Path $lab 'lab_ed25519'),
    '-o', ('UserKnownHostsFile=' + (Join-Path $lab 'known_hosts')),
    '-o', 'StrictHostKeyChecking=yes', '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=5', '-o', 'ServerAliveInterval=5', '-o', 'ServerAliveCountMax=2'
)
$gateway = 22701
$pos = 22702
$login = 'ubuntu@127.0.0.1'
$service = 'vpn-lab-web@pos.service'
$restoreTimer = 'pos-alert-drill-restore'
$mountpoint = $null

function Invoke-LabCommand([int]$Port, [string]$Command) {
    $output = & ssh.exe @sshOptions -p $Port $login $Command
    if ($LASTEXITCODE -ne 0) { throw "Lab command failed on SSH port $Port (exit $LASTEXITCODE)." }
    $output
}

function Write-DrillEvent([string]$Message) {
    '{0:o}  {1}' -f [DateTimeOffset]::UtcNow, $Message
}

function Get-GatewayEpoch {
    [double]::Parse((Invoke-LabCommand $gateway 'date +%s.%N'), [Globalization.CultureInfo]::InvariantCulture)
}

function Wait-Notification([string]$Status, [double]$After, [int]$TimeoutSeconds) {
    $seconds = [Math]::Floor($After)
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        $lines = Invoke-LabCommand $gateway "sudo -n journalctl -u checkout-alert-receiver.service --since @$seconds --no-pager -o cat"
        foreach ($line in $lines) {
            if (-not $line.StartsWith('{')) { continue }
            $event = $line | ConvertFrom-Json
            if ($event.received_unix -ge $After -and $event.status -eq $Status -and
                $event.labels.alertname -eq $alert -and $event.labels.instance -eq $instance -and
                $event.labels.mountpoint -eq $mountpoint) {
                $receivedUtc = ([DateTimeOffset]$event.received_at).ToUniversalTime()
                Write-Output (("{0:o}  Webhook {1} for {2} {3}" -f $receivedUtc, $Status, $instance, $mountpoint).TrimEnd())
                return
            }
        }
        Start-Sleep -Seconds 3
    } while ($timer.Elapsed.TotalSeconds -lt $TimeoutSeconds)
    throw "Timed out waiting for the $Status notification for $alert."
}

Invoke-LabCommand $gateway 'curl -fsS --max-time 5 http://127.0.0.1:9301/health'

if ($Scenario -eq 'Checkout') {
    $alert = 'POS checkout unreachable'
    $instance = 'pos-checkout'
    $check = 'curl -fsS --max-time 5 http://10.77.20.10:8080/healthz'
    Invoke-LabCommand $gateway $check | Out-Null
    $started = Get-GatewayEpoch
    Invoke-LabCommand $pos "sudo -n systemd-run --unit=$restoreTimer --on-active=3min /usr/bin/systemctl start $service" | Out-Null
    try {
        Invoke-LabCommand $pos "sudo -n systemctl stop $service"
        Write-DrillEvent 'POS service stop completed.'
        Wait-Notification 'firing' $started 135
    } finally {
        Invoke-LabCommand $pos "sudo -n systemctl start $service && sudo -n systemctl stop $restoreTimer.timer"
        Write-DrillEvent 'POS service start completed.'
    }
    Invoke-LabCommand $gateway $check | Out-Null
    Write-DrillEvent 'Gateway confirmed checkout recovered.'
    Wait-Notification 'resolved' $started 65
    return
}

$alert = 'Linux filesystem low free space'
$instance = 'vpn-lab-services'
$stage = Invoke-LabCommand $pos 'mktemp -d /tmp/checkout-disk-tools.XXXXXXXX'
$diskScript = "$stage/disk-drill.sh"
$diskDirectory = $null
try {
    scp.exe @sshOptions -P $pos (Join-Path $PSScriptRoot 'disk-drill.sh') "${login}:$diskScript"
    if ($LASTEXITCODE -ne 0) { throw 'Could not upload disk drill script.' }
    $diskDirectory = Invoke-LabCommand $pos "sudo -n bash $diskScript setup"
    if ($diskDirectory -notmatch '^/var/tmp/checkout-disk\.[a-zA-Z0-9]{8}$') { throw 'Unexpected disk drill directory.' }
    $mountpoint = "$diskDirectory/data"
    Write-DrillEvent "Created disposable filesystem at $mountpoint."
    $started = Get-GatewayEpoch
    Invoke-LabCommand $pos "sudo -n bash $diskScript fill $diskDirectory"
    Write-DrillEvent 'Test filesystem fill completed.'
    Wait-Notification 'firing' $started 400
    Invoke-LabCommand $pos "sudo -n bash $diskScript clear $diskDirectory"
    Write-DrillEvent 'Test filesystem space restored.'
    Wait-Notification 'resolved' $started 65
} finally {
    if ($diskDirectory -match '^/var/tmp/checkout-disk\.[a-zA-Z0-9]{8}$') {
        Invoke-LabCommand $pos "sudo -n bash $diskScript cleanup $diskDirectory"
        Write-DrillEvent 'Disposable filesystem removed.'
    }
    Invoke-LabCommand $pos "rm -f -- $diskScript && rmdir -- $stage"
}
