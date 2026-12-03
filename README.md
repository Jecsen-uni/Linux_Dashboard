# Linux Server Monitoring & Alerting

This project monitors two Ubuntu servers in a VirtualBox VPN lab. Node Exporter provides host metrics, Blackbox Exporter checks checkout availability, Prometheus collects both, and Grafana displays the results.

## Lab topology

| Role | Existing VM | Private services network | Windows SSH port |
| --- | --- | --- | --- |
| Gateway and monitoring host | `vpn-lab-gateway` | `10.77.20.1` | `22701` |
| Mock POS server | `vpn-lab-services` | `10.77.20.10` | `22702` |

The gateway reaches `http://10.77.20.10:8080/healthz` on the private services network. The endpoint belongs to `vpn-lab-web@pos.service` on the POS VM. Both VMs come from the sibling `VPN` project's bootstrap. Windows reaches each VM through its VirtualBox localhost SSH forward.

## Deploy metrics collection

The stack uses Ubuntu 24.04 packages and systemd on the existing VMs. Prometheus, Blackbox Exporter, and the gateway's Node Exporter listen on gateway loopback. The POS Node Exporter listens on its private services address. Prometheus scrapes every 15 seconds and retains data for seven days.

Install the packages on the gateway.

```bash
sudo apt-get update
sudo apt-get install --no-install-recommends prometheus prometheus-blackbox-exporter prometheus-node-exporter
```

Install Node Exporter on the POS VM.

```bash
sudo apt-get update
sudo apt-get install --no-install-recommends prometheus-node-exporter
```

From the project root on Windows, copy and apply the monitoring configuration. The script selects the configuration for the VM from its hostname and validates both YAML files on the gateway before installing them.

```powershell
$lab = Join-Path $env:LOCALAPPDATA 'VpnFirewallLab'
$key = Join-Path $lab 'lab_ed25519'
$hostsFile = Join-Path $lab 'known_hosts'
$options = @('-i', $key, '-o', "UserKnownHostsFile=$hostsFile", '-o', 'StrictHostKeyChecking=yes')

foreach ($port in 22702, 22701) {
    $stage = ssh.exe @options -p $port ubuntu@127.0.0.1 'mktemp -d /tmp/checkout-monitoring.XXXXXXXX'
    if ($LASTEXITCODE -ne 0) { throw "Could not create the staging directory on port $port." }
    scp.exe @options -P $port ./monitoring/configure.sh ./monitoring/prometheus.yml ./monitoring/blackbox.yml "ubuntu@127.0.0.1:${stage}/"
    if ($LASTEXITCODE -ne 0) { throw "Could not copy monitoring configuration to port $port." }
    ssh.exe @options -p $port ubuntu@127.0.0.1 "sudo bash $stage/configure.sh && rm $stage/configure.sh $stage/prometheus.yml $stage/blackbox.yml && rmdir $stage"
    if ($LASTEXITCODE -ne 0) { throw "Could not finish monitoring configuration on port $port." }
}
```

From the gateway, check readiness and query Prometheus. `up` should be `1` for both `linux-hosts` targets and for `checkout-http`. `probe_success` measures the HTTP check itself.

```bash
curl --fail http://127.0.0.1:9090/-/ready
curl --fail 'http://127.0.0.1:9090/api/v1/query?query=up'
curl --fail 'http://127.0.0.1:9090/api/v1/query?query=probe_success'
```

Run the instrumented checkout drill from Windows. It holds the outage long enough to observe a failed probe, restores checkout, and waits for a fresh successful probe. The expected sequence is `probe_success` moving from `1` to `0` to `1`, with the probe scrape reporting `up=1` at all three observations.

```powershell
.\scripts\Invoke-CheckoutDrill.ps1 -VerifyPrometheus
```

On December 2, 2026, Prometheus reported all three targets up. Both hosts returned CPU, available memory, and filesystem space metrics. The instrumented drill produced these results.

| Windows observation time (WIB) | Checkout probe | Exporter scrape |
| --- | --- | --- |
| 23:25:23.679 | Healthy (`1`) | Up (`1`) |
| 23:25:24.626 | Failed (`0`) | Up (`1`) |
| 23:25:39.817 | Recovered (`1`) | Up (`1`) |

Prometheus showed the failure about 0.59 seconds after the stop command completed. The direct gateway check recovered about 0.34 seconds after the start command completed, and the script observed a successful Prometheus probe about 14.86 seconds after that same start. These are polling observations from one run with a 15-second scrape interval.

A repeat drill at 23:28 WIB confirmed the same transitions. Prometheus showed the failure 6.08 seconds after stop completion and recovery 13.83 seconds after start completion. The exporter scrape stayed up at each observation.

## Grafana dashboard

Install the `grafana` OSS package on the gateway from the [Grafana Labs APT repository](https://grafana.com/docs/grafana/latest/setup-grafana/installation/debian/#install-from-apt-repository). From Windows, reuse the `$options` SSH settings above to copy and apply the provisioning files.

```powershell
$stage = ssh.exe @options -p 22701 ubuntu@127.0.0.1 'mktemp -d /tmp/checkout-grafana.XXXXXXXX'
if ($LASTEXITCODE -ne 0) { throw 'Could not create the Grafana staging directory.' }
$grafanaFiles = @(
    './grafana/configure.sh', './grafana/prometheus-datasource.yml',
    './grafana/dashboard-provider.yml', './grafana/linux-pos-overview.json',
    './grafana/alerts.yml', './grafana/alert-receiver.py',
    './grafana/checkout-alert-receiver.service'
)
scp.exe @options -P 22701 @grafanaFiles "ubuntu@127.0.0.1:${stage}/"
if ($LASTEXITCODE -ne 0) { throw 'Could not copy the Grafana provisioning files.' }
ssh.exe @options -p 22701 ubuntu@127.0.0.1 "sudo bash $stage/configure.sh && rm -- $stage/* && rmdir -- $stage"
if ($LASTEXITCODE -ne 0) { throw 'Could not finish Grafana provisioning.' }
```

On a fresh install, sign in as `admin` using the generated password. Retrieve it in your terminal before you start the tunnel.

```powershell
ssh.exe @options -p 22701 ubuntu@127.0.0.1 'sudo cut -d= -f2- /etc/grafana/checkout-admin.env'
.\scripts\Open-GrafanaTunnel.ps1
```

Open [Linux and POS Monitoring](http://127.0.0.1:13000/d/linux-pos-overview) while the tunnel is running. Grafana listens on gateway loopback. The **Host** selector filters CPU, memory, and disk panels. The checkout panels always show the gateway's probe of the mock POS endpoint. During a POS outage, **Checkout** can read **Unreachable** while **Exporter scrape** reads **Up**.

![Grafana during the checkout drill, with the checkout probe failing while the exporter and both hosts still report](docs/images/grafana-checkout-outage.png)

## Alerting and incident drills

The Grafana deployment provisions two rules. Prometheus scrapes every 15 seconds and Grafana evaluates every 20 seconds. Grafana's local webhook contact point sends firing and resolved events to a loopback receiver. That receiver writes each alert's labels, status, and receipt time to the gateway journal. Grafana records missing data and evaluation errors as separate states.

| Rule | Condition | Pending period | Severity |
| --- | --- | --- | --- |
| POS checkout unreachable | `probe_success` is zero for the mock checkout endpoint | 1 minute | Critical |
| Linux filesystem low free space | Available space below 15% on a monitored ext, XFS, Btrfs, or VFAT filesystem | 5 minutes | Warning |

Run either drill from PowerShell. Checkout stops the mock service until the firing event arrives, then restarts it and checks HTTP recovery. The POS VM schedules a three-minute fallback restart. The disk drill creates a disposable 128 MiB ext4 filesystem, fills that mount, removes the filler when the warning arrives, and waits for the resolved event before unmounting and removing the image.

```powershell
.\scripts\Invoke-AlertDrill.ps1 -Scenario Checkout
.\scripts\Invoke-AlertDrill.ps1 -Scenario Disk
```

To verify notification delivery on the gateway, run `sudo journalctl -u checkout-alert-receiver.service -o cat --since '15 minutes ago'`. Match the alert name, host or endpoint, and mount point to the incident. If a disk warning fires, run `df -h -- /path/to/the/reported/mount` on the reported host, then inspect the mount with `sudo du -xhd1 -- /path/to/the/reported/mount`. After restoring space, confirm that the reported mount recovers and Grafana delivers a resolved event. For checkout, follow the service troubleshooting steps below.

### Observed notifications

Both drills delivered firing and resolved notifications on December 3, 2026. The disk drill reached **9.75% free** on the disposable mount. After the alert resolved, the mount and its backing image were removed.

| Drill | Condition triggered (WIB) | Firing received | Recovery action (WIB) | Resolved received |
| --- | --- | --- | --- | --- |
| Checkout outage | 00:40:29, service stopped | 00:41:55 (~86 s) | 00:41:59, service started | 00:42:25 (~26 s) |
| Low disk space | 00:40:30, filler allocated | 00:45:55 (~5 min 25 s) | 00:45:57, filler removed | 00:46:10 (~13 s) |

Approximate durations compare the POS VM's service and disk events with the gateway webhook journal. They include the rule evaluation and notification delay in this lab.

## Baseline checkout drill

Run from PowerShell with both VMs running and the VPN lab's SSH key and trusted host keys in `%LOCALAPPDATA%\VpnFirewallLab`.

```powershell
.\scripts\Invoke-CheckoutDrill.ps1
```

The script checks that checkout is healthy from the gateway, briefly stops the mock POS service, and checks for a connection failure. It attempts to restart the service even if the failure check throws. On a successful run it verifies that the gateway receives HTTP `200` again.

| Windows observation time (WIB), November 30, 2026 | Result |
| --- | --- |
| 17:22:19.237 | Checkout returned HTTP `200` from the gateway. |
| 17:22:19.518 | The POS stop command returned successfully. |
| 17:22:19.825 | The gateway probe failed to connect (`curl` exit `7`). |
| 17:22:20.015 | The POS start command returned successfully. |
| 17:22:20.198 | The gateway probe returned HTTP `200` again. |

The scripted probe observed the failure about **0.31 seconds** after stop completion and verified recovery about **0.68 seconds** after stop completion. Those intervals include the SSH probe and use Windows timestamps. The service journal also showed the stop, start, and successful HTTP request. Both guest clocks were stale after resume and were corrected against Windows before this recorded run. Check guest UTC time after resuming a saved VM before comparing timestamps across hosts.

### Troubleshoot checkout

1. On the gateway, run `curl -v --max-time 5 http://10.77.20.10:8080/healthz` to check whether the gateway can connect and what status it receives.
2. On the POS VM, run `systemctl status vpn-lab-web@pos.service` and `journalctl -u vpn-lab-web@pos.service -n 20 --no-pager` to check service state and recent events.
3. If the service should be running, start it with `sudo systemctl start vpn-lab-web@pos.service` and repeat the gateway probe. Recovery is verified when the gateway receives HTTP `200`.

## Build status

- [x] Verify the gateway-to-POS path and run a baseline outage and recovery drill.
- [x] Scrape both hosts with Prometheus and probe checkout with Blackbox Exporter.
- [x] Build Grafana panels for CPU, memory, disk space, and checkout health.
- [x] Test low-disk and checkout alerts and record firing and resolved notification times.
