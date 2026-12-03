#!/usr/bin/env bash
set -euo pipefail

if (( EUID != 0 )) || [[ $(hostname -s) != vpn-lab-gateway ]]; then
    printf 'Run this script with sudo on vpn-lab-gateway.\n' >&2
    exit 1
fi

config_dir=$(dirname -- "${BASH_SOURCE[0]}")
python3 -m json.tool "$config_dir/linux-pos-overview.json" >/dev/null
systemctl cat grafana-server.service >/dev/null

install -Dm 0644 "$config_dir/prometheus-datasource.yml" \
    /etc/grafana/provisioning/datasources/checkout-lab.yml
install -Dm 0644 "$config_dir/dashboard-provider.yml" \
    /etc/grafana/provisioning/dashboards/checkout-lab.yml
install -Dm 0644 "$config_dir/linux-pos-overview.json" \
    /var/lib/grafana/checkout-dashboards/linux-pos-overview.json
install -Dm 0644 "$config_dir/alerts.yml" \
    /etc/grafana/provisioning/alerting/checkout-lab.yml
install -Dm 0644 "$config_dir/alert-receiver.py" \
    /usr/local/lib/checkout-monitoring/alert-receiver.py
install -Dm 0644 "$config_dir/checkout-alert-receiver.service" \
    /etc/systemd/system/checkout-alert-receiver.service

admin_env=/etc/grafana/checkout-admin.env
if [[ ! -e $admin_env && ! -e /var/lib/grafana/grafana.db ]]; then
    password=$(openssl rand -hex 24)
    (umask 077; printf 'GF_SECURITY_ADMIN_PASSWORD=%s\n' "$password" > "$admin_env")
fi

install -d -m 0755 /etc/systemd/system/grafana-server.service.d
cat > /etc/systemd/system/grafana-server.service.d/checkout-lab.conf <<'EOF'
[Service]
Environment=GF_SERVER_HTTP_ADDR=127.0.0.1
Environment=GF_SERVER_ROOT_URL=http://127.0.0.1:13000/
Environment=GF_USERS_ALLOW_SIGN_UP=false
Environment=GF_PLUGINS_PREINSTALL_DISABLED=true
EnvironmentFile=-/etc/grafana/checkout-admin.env
EOF

systemctl daemon-reload
systemctl enable checkout-alert-receiver.service
systemctl restart checkout-alert-receiver.service
systemctl enable grafana-server.service
systemctl restart grafana-server.service

for attempt in {1..60}; do
    if curl --fail --silent --max-time 2 http://127.0.0.1:3000/api/health >/dev/null; then
        printf 'Grafana is ready.\n'
        exit 0
    fi
    sleep 2
done

printf 'Grafana did not become ready. Check journalctl -u grafana-server.\n' >&2
exit 1
