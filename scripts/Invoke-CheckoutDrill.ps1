[CmdletBinding()]
param([switch]$VerifyPrometheus)

$ErrorActionPreference = 'Stop'
$PSNativeCommandUseErrorActionPreference = $false

$lab = Join-Path $env:LOCALAPPDATA 'VpnFirewallLab'
$key = Join-Path $lab 'lab_ed25519'
$knownHosts = Join-Path $lab 'known_hosts'
$sshOptions = @(
    '-i', $key,
    '-o', "UserKnownHostsFile=$knownHosts",
    '-o', 'StrictHostKeyChecking=yes',
    '-o', 'BatchMode=yes',
    '-o', 'ConnectTimeout=5'
)
$service = 'vpn-lab-web@pos.service'
$gatewayPort = 22701
$posPort = 22702
$probe = "curl --noproxy '*' --silent --output /dev/null --write-out '%{http_code}' --connect-timeout 2 --max-time 5 http://10.77.20.10:8080/healthz"
$probeSelector = [Uri]::EscapeDataString('{__name__=~"up|probe_success",job="checkout-http",instance="pos-checkout"}')
$query = "curl --noproxy '*' --fail --silent --show-error --max-time 5 'http://127.0.0.1:9090/api/v1/query?query=$probeSelector'"

function Invoke-LabSsh {
    param([int]$Port, [string]$Command)

    $output = & ssh.exe @sshOptions -p $Port ubuntu@127.0.0.1 $Command 2>&1
    [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        Output = ($output -join "`n").Trim()
    }
}

function Assert-LabSshSucceeded {
    param($Result, [string]$Action)

    if ($Result.ExitCode -ne 0) {
        throw "$Action failed (exit $($Result.ExitCode)). $($Result.Output)"
    }
}

function Write-DrillEvent {
    param([string]$Message)

    Write-Output ('{0:o}  {1}' -f [DateTimeOffset]::UtcNow, $Message)
}

function Wait-CheckoutProbe {
    param([string]$Expected)

    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        $response = Invoke-LabSsh $gatewayPort $query
        Assert-LabSshSucceeded $response 'Querying Prometheus'
        $data = $response.Output | ConvertFrom-Json
        $probeSuccess = $data.data.result | Where-Object { $_.metric.__name__ -eq 'probe_success' }
        $scrapeUp = $data.data.result | Where-Object { $_.metric.__name__ -eq 'up' }
        if ($probeSuccess -and $scrapeUp -and $probeSuccess.value[1] -eq $Expected -and $scrapeUp.value[1] -eq '1') {
            Write-DrillEvent "Prometheus reported probe_success=$Expected and up=1 for pos-checkout."
            return
        }
        Start-Sleep -Seconds 2
    } while ($timer.Elapsed.TotalSeconds -lt 40)

    throw "Prometheus did not report probe_success=$Expected for pos-checkout within the drill timeout."
}

$baseline = Invoke-LabSsh $gatewayPort $probe
Assert-LabSshSucceeded $baseline 'Baseline probe'
if ($baseline.Output -ne '200') {
    throw "Expected HTTP 200 before the drill. Received $($baseline.Output)."
}
Assert-LabSshSucceeded (Invoke-LabSsh $posPort "systemctl is-active --quiet $service") 'Checking the POS service'
Assert-LabSshSucceeded (Invoke-LabSsh $posPort "sudo -n -l /usr/bin/systemctl start $service") 'Checking recovery permissions'
Write-DrillEvent 'Baseline confirmed from gateway (HTTP 200).'
if ($VerifyPrometheus) {
    Wait-CheckoutProbe '1'
}

try {
    Write-DrillEvent 'Sent POS service stop command.'
    Assert-LabSshSucceeded (Invoke-LabSsh $posPort "sudo -n /usr/bin/systemctl stop $service") 'Stopping the POS service'
    Write-DrillEvent 'POS service stop completed.'

    $during = Invoke-LabSsh $gatewayPort $probe
    if ($during.ExitCode -ne 7 -or $during.Output -ne '000') {
        throw "Expected curl connection failure from the gateway. Received exit $($during.ExitCode), output '$($during.Output)'."
    }
    Write-DrillEvent 'Gateway confirmed checkout unreachable (curl exit 7).'
    if ($VerifyPrometheus) {
        Wait-CheckoutProbe '0'
    }
}
finally {
    Assert-LabSshSucceeded (Invoke-LabSsh $posPort "sudo -n /usr/bin/systemctl start $service") 'Restarting the POS service'
    Write-DrillEvent 'POS service start completed.'
}

foreach ($attempt in 1..5) {
    $recovery = Invoke-LabSsh $gatewayPort $probe
    if ($recovery.ExitCode -eq 0 -and $recovery.Output -eq '200') {
        Write-DrillEvent 'Gateway verified checkout recovery (HTTP 200).'
        if ($VerifyPrometheus) {
            Wait-CheckoutProbe '1'
        }
        return
    }
    if ($attempt -lt 5) {
        Start-Sleep -Seconds 1
    }
}

throw "Checkout did not return HTTP 200 after the service restart. Last probe exited $($recovery.ExitCode) with output '$($recovery.Output)'."
