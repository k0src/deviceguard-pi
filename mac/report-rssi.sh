#!/bin/bash
set -e

if [ "$#" -lt 2 ] || [ "$#" -gt 3 ]; then
  echo "Usage: $0 PI_HOTSPOT_IPV4 MAC_IPV4 [NETMASK]" >&2
  exit 1
fi
pi_address=$1
mac_address=$2
netmask=${3:-255.255.255.0}
sudo -v
wifi_if=$(LC_ALL=C sudo -n /usr/sbin/networksetup -listallhardwareports | awk '/^Hardware Port: Wi-Fi$/ {getline; print $2; exit}')
if [ -z "$wifi_if" ]; then
  echo "Could not find the Mac's Wi-Fi interface." >&2
  exit 1
fi

sudo /sbin/ifconfig "$wifi_if" inet "$mac_address" netmask "$netmask" alias
trap 'sudo -n /sbin/ifconfig "$wifi_if" inet "$mac_address" -alias 2>/dev/null || true' EXIT
trap 'exit 0' INT TERM

read_rssi() {
  local rssi
  rssi=$(sudo -n /usr/bin/wdutil info | awk '/^[[:space:]]*RSSI[[:space:]]*:/ { for (i = 1; i <= NF; i++) if ($i ~ /^-[0-9]+$/) {print $i; exit} }')
  if [[ ! $rssi =~ ^-[1-9][0-9]*$ ]]; then
    echo "macOS did not report RSSI. Check that the Mac is joined to Pi-Ranging-Test." >&2
    return 1
  fi
  printf '%s\n' "$rssi"
}

echo "Hold the Mac about one meter from the Pi for five samples."
samples=()
for ((i = 0; i < 5; i++)); do
  sample=$(read_rssi)
  samples+=("$sample")
  sleep 1
done
reference=$(printf '%s\n' "${samples[@]}" | sort -n | sed -n '3p')
echo "One-meter reference: $reference dBm"

while true; do
  rssi=$(read_rssi)
  /usr/bin/curl --noproxy '*' --interface "$mac_address" --max-time 3 -fsS \
    -H 'Content-Type: application/json' \
    --data "{\"rssiDbm\":$rssi,\"referenceRssiDbm\":$reference}" \
    "http://$pi_address:8765/sample"
  printf 'Sent %s dBm\n' "$rssi"
  sleep 1
done
