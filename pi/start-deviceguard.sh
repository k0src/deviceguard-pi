#!/bin/bash
set -e

# A non-interactive SSH shell may omit the directories used by Pi networking tools.
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin"
if ! command -v iw >/dev/null 2>&1; then
  echo "The Pi is missing the iw command. Install the iw package on the Pi." >&2
  exit 1
fi

cd "$HOME"
stage=${1:-}
if [[ ! $stage =~ ^wifi-ranging/\.update\.[a-zA-Z0-9]+$ || ! -d $stage ]]; then
  echo "Use start.sh on the Mac to deploy DeviceGuard." >&2
  exit 1
fi
trap 'rm -rf -- "$stage"' EXIT

exec 8>wifi-ranging/.start.lock
if ! flock -n 8; then
  echo "DeviceGuard is already being started by another session." >&2
  exit 1
fi

read -r client_ip client_port pi_ip server_port <<< "$SSH_CONNECTION"
uplink=$(ip -o -4 addr show scope global | awk -v target="$pi_ip" '
  { split($4, address, "/"); if (address[1] == target) { print $2; exit } }
')
if [ -z "$uplink" ]; then
  echo "Connect over IPv4 SSH to the Pi on your regular network." >&2
  exit 1
fi

uplink_phy=$(iw dev "$uplink" info 2>/dev/null | awk '$1 == "wiphy" {print $2}')
ap_interface=
for candidate in /sys/class/net/*/phy80211; do
  [ -e "$candidate" ] || continue
  iface=${candidate%/phy80211}
  iface=${iface##*/}
  [ "$iface" != "$uplink" ] || continue
  phy=$(iw dev "$iface" info | awk '$1 == "wiphy" {print $2}')
  [ -n "$phy" ] && [ "$phy" != "$uplink_phy" ] || continue
  iw phy "phy$phy" info | grep -Eq '^[[:space:]]*\* AP[[:space:]]*$' || continue
  [ "$(sudo -n wpa_cli -i "$iface" ping)" = PONG ] || continue
  ap_interface=$iface
  break
done
if [ -z "$ap_interface" ]; then
  echo "The Pi needs a second Wi-Fi radio that supports a hotspot. Check the USB adapter." >&2
  exit 1
fi

files=(check-link.sh deviceguard.py deviceguard_service.py deviceguard_ntfy.py ranging.py)
for file in "${files[@]}"; do
  [ -s "$stage/$file" ] || exit 1
  mv -- "$stage/$file" "wifi-ranging/$file"
done

project="$HOME/wifi-ranging"
topic=$(python3 "$project/deviceguard_ntfy.py" setup)
active_units=$(sudo -n systemctl list-units --type=service --no-legend --no-pager)
while IFS= read -r old_unit; do
  [ -n "$old_unit" ] || continue
  sudo -n systemctl stop "$old_unit"
done <<< "$(printf '%s\n' "$active_units" |
  awk '$1 ~ /^wifi-ranging-live-[0-9-]+\.service$/ {print $1}')"
read -r hotspot_ip mac_ip <<< "$(python3 - "$pi_ip" "$client_ip" <<'PY'
from ipaddress import IPv4Network
import subprocess
import sys

in_use = [IPv4Network(value + "/32") for value in sys.argv[1:]]
routes = subprocess.check_output(["ip", "-4", "route", "show", "table", "all"],
                                 universal_newlines=True)
for line in routes.splitlines():
    try:
        in_use.append(IPv4Network(line.split()[0], strict=False))
    except (IndexError, ValueError):
        pass
for pool in ("172.16.0.0/12", "192.168.0.0/16"):
    for network in IPv4Network(pool).subnets(new_prefix=24):
        if not any(network.overlaps(existing) for existing in in_use):
            print(network.network_address + 1, network.network_address + 2)
            sys.exit()
sys.exit("No unused hotspot subnet found.")
PY
)"
if [ -z "$hotspot_ip" ] || [ -z "$mac_ip" ]; then
  exit 1
fi

unit="wifi-ranging-live-$(date +%s)-$$"
shutdown_token=$(od -An -N32 -tx1 /dev/urandom | tr -d ' \n')
sudo -n systemd-run --unit="$unit" --setenv="DEVICEGUARD_SHUTDOWN_TOKEN=$shutdown_token" \
  /bin/bash "$project/check-link.sh" \
  "$pi_ip" --serve "$ap_interface" "$hotspot_ip/24" "$mac_ip" >&2

probe_http() {
  python3 - "$pi_ip" "$hotspot_ip" <<'PY'
from http.client import HTTPException
from urllib.request import ProxyHandler, build_opener
import sys

opener = build_opener(ProxyHandler({}))
for host in sys.argv[1:]:
    url = "http://{}:8765/status".format(host)
    try:
        with opener.open(url, timeout=1) as response:
            if response.getcode() != 200:
                sys.exit("{} returned HTTP {}".format(url, response.getcode()))
    except (OSError, HTTPException) as error:
        sys.exit("{}: {}".format(url, error))
PY
}

startup_problem="The hotspot password file is unavailable."
for ((attempt = 0; attempt < 24; attempt++)); do
  password=$(sudo -n cat -- "$project/hotspot-password" 2>/dev/null || true)
  if [[ $password =~ ^[a-f0-9]{16}$ ]] && startup_problem=$(probe_http 2>&1); then
    printf 'DEVICEGUARD_READY\t%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$pi_ip" "$hotspot_ip" "$mac_ip" "$password" "$unit" "$shutdown_token"
    printf '%s\n' "$topic"
    exit 0
  fi
  sudo -n systemctl is-active --quiet "$unit" || break
  sleep 1
done
echo "DeviceGuard did not pass the Pi readiness check. $startup_problem" >&2
sudo -n journalctl -u "$unit" -o cat -n 18 --no-pager | sed '/^Join Pi-Ranging-Test with password /d' >&2
sudo -n systemctl stop "$unit"
exit 1
