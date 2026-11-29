set -e
if [ "$#" -ne 5 ] || { [ "$2" != --serve ] && [ "$2" != --check ]; }; then
  echo "Usage: $0 MANAGEMENT_IPV4 --serve|--check AP_INTERFACE HOTSPOT_IPV4/PREFIX MAC_IPV4" >&2
  exit 1
fi
management_ip=$1
mode=$2
ap_interface=$3
test_address=$4
mac_address=$5
management_interface=$(ip -o -4 addr show scope global | awk -v target="$management_ip" '
  { split($4, address, "/"); if (address[1] == target) {print $2; exit} }
')
if [ -z "$management_interface" ] || [ "$management_interface" = "$ap_interface" ]; then
  echo "The management IPv4 address must belong to an interface other than $ap_interface." >&2
  exit 1
fi
if ! python3 - "$management_ip" "$test_address" "$mac_address" <<'PY'
from ipaddress import IPv4Address, IPv4Interface
import sys

try:
    management = IPv4Address(sys.argv[1])
    hotspot = IPv4Interface(sys.argv[2])
    mac = IPv4Address(sys.argv[3])
    if management in hotspot.network or mac not in hotspot.network or mac == hotspot.ip:
        raise ValueError()
    for address in (hotspot.ip, mac):
        if address in (hotspot.network.network_address, hotspot.network.broadcast_address):
            raise ValueError()
except ValueError:
    sys.exit(1)
PY
then
  echo "Use distinct Pi and Mac IPv4 addresses on a hotspot subnet separate from management." >&2
  exit 1
fi

exec 9>/run/lock/wifi-ranging.lock
if ! flock -n 9; then
  echo "A Wi-Fi ranging service is already running. Stop it before starting another."
  exit 1
fi
wpa() { wpa_cli -i "$ap_interface" "$@"; }
ok() {
  if [ "$(wpa "$@")" != OK ]; then
    echo "wpa_cli failed: $1 ${3:-}" >&2
    exit 1
  fi
}

ap_status=$(wpa status)
if grep -q '^mode=AP$' <<< "$ap_status"; then
  if ! grep -q '^ssid=Pi-Ranging-Test$' <<< "$ap_status"; then
    echo "$ap_interface is already running a different access point."
    exit 1
  fi
  ok reconfigure
fi
profiles=$(wpa list_networks)
old_links=$(printf '%s\n' "$profiles" | awk -F '\t' '$1 ~ /^[0-9]+$/ && $4 !~ /DISABLED|P2P-PERSISTENT/ { print $1 }')
home_profile=$(printf '%s\n' "$profiles" | awk -F '\t' '$1 ~ /^[0-9]+$/ && $4 ~ /\[CURRENT\]/ { print $1; exit }')
was_up=0
if ip -o link show dev "$ap_interface" | grep -Eq '<([^>,]+,)*UP([,>])'; then was_up=1; fi
ap=$(wpa add_network)
case "$ap" in ''|*[!0-9]*) echo "Could not create the hotspot profile."; exit 1;; esac
switched=0
address_added=0

cleanup() {
  if [ "$address_added" -eq 1 ]; then
    ip -4 addr del "$test_address" dev "$ap_interface" || true
  fi
  wpa remove_network "$ap" >/dev/null || true
  if [ "$switched" -eq 1 ]; then
    if [ -n "$home_profile" ] && [ "$(wpa select_network "$home_profile")" = OK ]; then
      for id in $old_links; do wpa enable_network "$id" no-connect >/dev/null || true; done
    elif [ "$was_up" -eq 1 ] && [ "$(wpa reconfigure)" != OK ]; then
      echo "Could not reload the saved $ap_interface configuration."
    fi
  fi
  if [ "$was_up" -eq 0 ]; then ip link set "$ap_interface" down; fi
}
trap cleanup EXIT
trap 'exit 0' TERM INT

script_dir=$(dirname "$0")
password_file="$script_dir/hotspot-password"
password=$(cat "$password_file" 2>/dev/null || true)
if [[ ! $password =~ ^[a-f0-9]{16}$ ]]; then
  password=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
  (umask 077; printf '%s\n' "$password" > "$password_file")
fi
ok set_network "$ap" ssid '"Pi-Ranging-Test"'
ok set_network "$ap" mode 2
ok set_network "$ap" frequency 2437
ok set_network "$ap" proto RSN
ok set_network "$ap" key_mgmt WPA-PSK
ok set_network "$ap" pairwise CCMP
ok set_network "$ap" group CCMP
ok set_network "$ap" psk "\"$password\""
ip link set "$ap_interface" up
switched=1
ok select_network "$ap"

for ((i = 0; i < 15; i++)); do
  if iw dev "$ap_interface" info | grep -q 'type AP'; then break; fi
  sleep 1
done
if ! iw dev "$ap_interface" info | grep -q 'type AP'; then
  echo "$ap_interface did not enter AP mode."
  exit 1
fi

ip -4 addr replace "$test_address" dev "$ap_interface"
address_added=1
echo "Join Pi-Ranging-Test with password $password"
if [ "$mode" = --serve ]; then
  ntfy_args=()
  if [ -f "$script_dir/deviceguard-ntfy.json" ]; then
    ntfy_args=(--ntfy-config "$script_dir/deviceguard-ntfy.json")
  fi
  python3 "$script_dir/ranging.py" --bind "$management_ip" --sample-bind "${test_address%/*}" \
    --state-db "$script_dir/deviceguard.sqlite3" "${ntfy_args[@]}"
  exit
fi
echo "Ping target: ${test_address%/*}"
for ((i = 0; i < 60; i++)); do
  dump=$(iw dev "$ap_interface" station dump 2>&1) || true
  if [ -n "$dump" ]; then printf '%s\n' "$dump"; fi
  if ! grep -Eq '^[[:space:]]+signal( avg)?:' <<< "$dump"; then
    peers=$({
      wpa all_sta 2>/dev/null || true
      ip -4 neigh show to "$mac_address" dev "$ap_interface" | awk '/ lladdr / { for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i+1) }'
    } | grep -Ei '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' | sort -u)
    for peer in $peers; do
      echo "Checking station $peer directly"
      iw dev "$ap_interface" station get "$peer" 2>&1 || true
    done
  fi
  sleep 3
done
