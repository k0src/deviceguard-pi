#!/bin/bash
set -e
cd "$(dirname "$0")"

copy_pairing=false
if [ "${1:-}" = --pair ]; then
  copy_pairing=true
  shift
fi
if [ "$#" -gt 1 ]; then
  echo "Usage: ./start.sh [--pair] [pi@hostname]" >&2
  exit 1
fi

sudo -v
wifi_device=$(LC_ALL=C sudo -n /usr/sbin/networksetup -listallhardwareports |
  awk '/^Hardware Port: Wi-Fi$/ {getline; print $2; exit}')
if [ -z "$wifi_device" ]; then
  echo "Run this script on the Mac with Wi-Fi enabled." >&2
  exit 1
fi
home_network=$(LC_ALL=C sudo -n /usr/sbin/networksetup -getairportnetwork "$wifi_device" 2>/dev/null |
  sed -n -e 's/^Current Wi-Fi Network: //p' -e 's/^Current AirPort Network: //p')
hotspot=Pi-Ranging-Test
work=$(mktemp -d /tmp/deviceguard-start.XXXXXX)
socket="$work/ssh"
target=${1:-raspberrypi.local}
stage=
left_home=false

cleanup() {
  if [ -n "$stage" ]; then
    ssh -S "$socket" -o BatchMode=yes -o ConnectTimeout=2 "$target" "rm -rf -- '$stage'" >/dev/null 2>&1 || true
  fi
  if [ -S "$socket" ]; then
    ssh -S "$socket" -O exit "$target" >/dev/null 2>&1 || true
  fi
  rmdir "$work" 2>/dev/null || true
  if "$left_home" && [ -n "$home_network" ] && [ "$home_network" != "$hotspot" ]; then
    sudo -n /usr/sbin/networksetup -setairportnetwork "$wifi_device" "$home_network" >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

connect() {
  if [[ ! $target =~ ^([a-zA-Z0-9_][a-zA-Z0-9_.-]*@)?[a-zA-Z0-9][a-zA-Z0-9.-]*$ ]]; then
    echo "Enter a Pi hostname, IPv4 address, or user@hostname." >&2
    return 1
  fi
  [[ $target = *@* ]] || target="pi@$target"
  ssh -4 -o ConnectTimeout=6 -o ServerAliveInterval=5 -o ServerAliveCountMax=2 \
    -M -S "$socket" -fnNT "$target"
}

if ! connect; then
  if [ "$#" -gt 0 ] || [ ! -t 0 ]; then
    echo "Start from your regular Wi-Fi and use your Pi's SSH hostname or address." >&2
    exit 1
  fi
  printf 'Pi hostname or IPv4 address: '
  read -r target
  connect
fi

echo "Starting DeviceGuard on $target..."
staging_path=$(ssh -4 -S "$socket" "$target" 'mkdir -p wifi-ranging && mktemp -d wifi-ranging/.update.XXXXXX')
if [[ ! $staging_path =~ ^wifi-ranging/\.update\.[a-zA-Z0-9]+$ ]]; then
  echo "The Pi returned an unexpected staging path." >&2
  exit 1
fi
stage=$staging_path
scp -q -4 -o "ControlPath=$socket" pi/start-deviceguard.sh pi/check-link.sh pi/deviceguard.py \
  pi/deviceguard_service.py pi/deviceguard_ntfy.py pi/ranging.py "$target:$stage/"
result=$(ssh -4 -S "$socket" "$target" "bash '$stage/start-deviceguard.sh' '$stage'")
stage=
ready=$(printf '%s\n' "$result" | awk -F '\t' '$1 == "DEVICEGUARD_READY" {print; exit}')
IFS=$'\t' read -r tag pi_ip hotspot_ip mac_ip password <<< "$ready"
if [[ $tag != DEVICEGUARD_READY || ! $password =~ ^[a-f0-9]{16}$ ]]; then
  echo "The Pi did not return its hotspot settings." >&2
  exit 1
fi

if "$copy_pairing"; then
  pairing=$(ssh -4 -S "$socket" "$target" 'python3 wifi-ranging/deviceguard_ntfy.py pairing')
  printf '%s' "$pairing" | /usr/bin/pbcopy
  echo "Pi pairing copied. Paste it into DeviceGuard on the iPhone."
fi
ssh -S "$socket" -O exit "$target" >/dev/null 2>&1 || true

printf '%s\n' "$result" | sed -n '/^Notification topic:/p'
echo "Joining $hotspot..."
sudo -v
left_home=true

report() {
  DEVICEGUARD_HOTSPOT_PASSWORD="$password" /bin/bash mac/report-rssi.sh "$hotspot_ip" "$mac_ip"
}

if sudo -n /usr/sbin/networksetup -setairportnetwork "$wifi_device" "$hotspot" "$password" >/dev/null 2>&1; then
  if report; then
    exit 0
  else
    outcome=$?
    [ "$outcome" -eq 2 ] || exit "$outcome"
  fi
fi

if [ ! -t 0 ]; then
  echo "Automatic Wi-Fi join failed. Run the script in Terminal to join manually." >&2
  exit 1
fi
printf 'Select %s in the Mac Wi-Fi menu, use password %s, then press Return here.\n' "$hotspot" "$password"
read -r _
report
