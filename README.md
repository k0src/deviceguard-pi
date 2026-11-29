# DeviceGuard

The Mac measures the Pi hotspot's Wi-Fi signal. The Pi estimates distance, runs the alarm, and records events in SQLite. The iPhone can read local status on home Wi-Fi and receive push alerts through the ntfy Home Screen app.

## Update and start the Pi

On the Mac, join home Wi-Fi and run this from the project folder. Set `pi_ip` to the Pi's current home-network IPv4 address. The Pi uses `wlan0` for the hotspot in this example.

```bash
pi_ip=10.0.0.12
scp pi/check-link.sh pi/ranging.py pi/deviceguard.py pi/deviceguard_service.py pi/deviceguard_ntfy.py "pi@$pi_ip:wifi-ranging/" &&
ssh -4 -T "pi@$pi_ip" 'bash -s' <<'PI'
set -e
cd "$HOME/wifi-ranging"
python3 deviceguard_ntfy.py setup
read -r client_addr client_port pi_ip server_port <<< "$SSH_CONNECTION"
sudo systemctl stop 'wifi-ranging-live-*.service'
unit="wifi-ranging-live-$(date +%s)"
sudo systemd-run --unit="$unit" /bin/bash "$PWD/check-link.sh" "$pi_ip" --serve wlan0 192.168.37.1/24 192.168.37.2
sleep 5
sudo journalctl -u "$unit" -o cat -n 12 --no-pager
PI
```

Copy the notification topic from the setup output into the ntfy Home Screen app on the iPhone. Setup keeps the existing pairing when run again. To reuse a specific subscription on first setup, pass its prefix (everything before `-alarm-notifications`) to `setup`.

## Test the alarm

1. On the Mac, join **Pi-Ranging-Test** using the password printed during startup. In one Terminal tab, keep the Mac about one meter from the Pi while running `bash mac/report-rssi.sh 192.168.37.1 192.168.37.2`. Leave it printing samples.
2. From a second Mac Terminal tab, check status and wait for `presence` to be `inside` before arming.

   ```bash
   curl --noproxy 192.168.37.1 --interface 192.168.37.2 -sS http://192.168.37.1:8765/status
   curl --noproxy 192.168.37.1 --interface 192.168.37.2 -sS -H 'Content-Type: application/json' -d '{"mode":"alarm"}' http://192.168.37.1:8765/mode
   ```

3. Put the iPhone on cellular and lock it. Switch the Mac back to home Wi-Fi. After about ten seconds without samples, the iPhone should receive a **DeviceGuard alarm** push.
4. From the Mac on home Wi-Fi, fetch a fresh status and disarm via ntfy. Each command waits for the Pi's reply.

   ```bash
   ssh -4 pi@10.0.0.12 'python3 ~/wifi-ranging/deviceguard_ntfy.py status'
   ssh -4 pi@10.0.0.12 'python3 ~/wifi-ranging/deviceguard_ntfy.py mode idle'
   ```

The first reply should show an active `signal_lost` alarm. The second should show Idle mode and the event's clear time. The Pi keeps pending alarm notifications in SQLite and retries delivery after its internet connection returns.

On home Wi-Fi, the iPhone can also read `/reading` or `/status` at the address from the startup log. To shut down the Pi service, use `ssh -4 pi@10.0.0.12 "sudo systemctl stop 'wifi-ranging-live-*.service'"`.
