#!/usr/bin/env bash
set -euo pipefail

if (( EUID != 0 )); then
    printf 'Run this script with sudo on a lab VM.\n' >&2
    exit 1
fi

case "$(hostname -s)" in
    vpn-lab-gateway) node_address=127.0.0.1 ;;
    vpn-lab-services) node_address=10.77.20.10 ;;
    *) printf 'This script configures only the VPN lab gateway and services VMs.\n' >&2; exit 1 ;;
esac

config_dir=$(dirname -- "${BASH_SOURCE[0]}")
services=(prometheus-node-exporter.service)

write_override() {
    local unit=$1 command=$2
    local directory="/etc/systemd/system/$unit.d"

    install -d -m 0755 "$directory"
    printf '[Unit]\nWants=network-online.target\nAfter=network-online.target\n\n[Service]\nExecStart=\nExecStart=%s\n' \
        "$command" > "$directory/checkout-monitoring.conf"
}

test -x /usr/bin/prometheus-node-exporter
if [[ $node_address == 127.0.0.1 ]]; then
    promtool check config "$config_dir/prometheus.yml"
    prometheus-blackbox-exporter --config.check --config.file="$config_dir/blackbox.yml"
    install -m 0644 "$config_dir/prometheus.yml" /etc/prometheus/prometheus.yml
    install -m 0644 "$config_dir/blackbox.yml" /etc/prometheus/blackbox.yml
    write_override prometheus-blackbox-exporter.service '/usr/bin/prometheus-blackbox-exporter --config.file=/etc/prometheus/blackbox.yml --web.listen-address=127.0.0.1:9115'
    write_override prometheus.service '/usr/bin/prometheus --config.file=/etc/prometheus/prometheus.yml --storage.tsdb.path=/var/lib/prometheus/metrics2 --storage.tsdb.retention.time=7d --web.listen-address=127.0.0.1:9090'
    services+=(prometheus-blackbox-exporter.service prometheus.service)
fi

write_override prometheus-node-exporter.service "/usr/bin/prometheus-node-exporter --web.listen-address=$node_address:9100"
systemctl daemon-reload
systemctl enable "${services[@]}"
systemctl restart "${services[@]}"
