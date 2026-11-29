set -e
exec 9>/run/lock/wifi-ranging-wlan0.lock
if ! flock -n 9; then
  echo "A Wi-Fi ranging service already owns wlan0. Stop it before starting another."
  exit 1
fi
wpa() { wpa_cli -i wlan0 "$@"; }
ok() {
  if [ "$(wpa "$@")" != OK ]; then
    echo "wpa_cli failed: $1 ${3:-}" >&2
    exit 1
  fi
}

test_address=192.168.37.1/24
management_ip=${1:-}
mode=${2:-}
management_connected() {
  [ -n "$management_ip" ] &&
    ip -o -4 addr show dev wlan1 scope global | awk -v target="$management_ip" '
      { split($4, address, "/"); if (address[1] == target) found = 1 }
      END { exit !found }
    ' && iw dev wlan1 link | grep -q '^Connected to '
}

wlan0_status=$(wpa status)
if [ "$mode" = --serve ] || [ -n "$(ip -o addr show dev wlan0 scope global)" ] ||
   grep -q '^wpa_state=COMPLETED$' <<< "$wlan0_status"; then
  if ! management_connected; then
    echo "Connect to the Pi on wlan1 and pass its IPv4 address to run Wi-Fi ranging."
    exit 1
  fi
fi
if grep -q '^mode=AP$' <<< "$wlan0_status"; then
  if ! grep -q '^ssid=Pi-Ranging-Test$' <<< "$wlan0_status"; then
    echo "wlan0 is already running a different access point."
    exit 1
  fi
  ok reconfigure
  wlan0_status=$(wpa status)
fi
profiles=$(wpa list_networks)
old_links=$(printf '%s\n' "$profiles" | awk -F '\t' '$1 ~ /^[0-9]+$/ && $4 !~ /DISABLED|P2P-PERSISTENT/ { print $1 }')
home_profile=$(printf '%s\n' "$profiles" | awk -F '\t' '$1 ~ /^[0-9]+$/ && $4 ~ /\[CURRENT\]/ { print $1; exit }')
was_up=0
if ip -o link show dev wlan0 | grep -Eq '<([^>,]+,)*UP([,>])'; then was_up=1; fi
ap=$(wpa add_network)
case "$ap" in ''|*[!0-9]*) echo "Could not create the hotspot profile."; exit 1;; esac
switched=0
address_added=0

cleanup() {
  if [ "$address_added" -eq 1 ]; then
    ip -4 addr del "$test_address" dev wlan0 || true
  fi
  wpa remove_network "$ap" >/dev/null || true
  if [ "$switched" -eq 1 ]; then
    if [ -n "$home_profile" ] && [ "$(wpa select_network "$home_profile")" = OK ]; then
      for id in $old_links; do wpa enable_network "$id" no-connect >/dev/null || true; done
    elif [ "$was_up" -eq 1 ] && [ "$(wpa reconfigure)" != OK ]; then
      echo "Could not reload the saved wlan0 configuration."
    fi
  fi
  if [ "$was_up" -eq 0 ]; then ip link set wlan0 down; fi
}
trap cleanup EXIT
trap 'exit 0' TERM INT

password=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n')
ok set_network "$ap" ssid '"Pi-Ranging-Test"'
ok set_network "$ap" mode 2
ok set_network "$ap" frequency 2437
ok set_network "$ap" proto RSN
ok set_network "$ap" key_mgmt WPA-PSK
ok set_network "$ap" pairwise CCMP
ok set_network "$ap" group CCMP
ok set_network "$ap" psk "\"$password\""
ip link set wlan0 up
switched=1
ok select_network "$ap"

for ((i = 0; i < 15; i++)); do
  if iw dev wlan0 info | grep -q 'type AP'; then break; fi
  sleep 1
done
if ! iw dev wlan0 info | grep -q 'type AP'; then
  echo "wlan0 did not enter AP mode."
  exit 1
fi

ip -4 addr replace "$test_address" dev wlan0
address_added=1
echo "Join Pi-Ranging-Test with password $password"
if [ "$mode" = --serve ]; then
  python3 "$(dirname "$0")/ranging.py" --bind "$management_ip" --sample-bind "${test_address%/*}"
  exit
fi
echo "Ping target: ${test_address%/*}"
for ((i = 0; i < 60; i++)); do
  dump=$(iw dev wlan0 station dump 2>&1) || true
  if [ -n "$dump" ]; then printf '%s\n' "$dump"; fi
  if ! grep -Eq '^[[:space:]]+signal( avg)?:' <<< "$dump"; then
    peers=$({
      wpa all_sta 2>/dev/null || true
      ip -4 neigh show to 192.168.37.2 dev wlan0 | awk '/ lladdr / { for (i = 1; i < NF; i++) if ($i == "lladdr") print $(i+1) }'
    } | grep -Ei '^([0-9a-f]{2}:){5}[0-9a-f]{2}$' | sort -u)
    for peer in $peers; do
      echo "Checking station $peer directly"
      iw dev wlan0 station get "$peer" 2>&1 || true
    done
  fi
  sleep 3
done
