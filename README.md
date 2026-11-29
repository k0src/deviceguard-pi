- laptop: measures pi's wifi signal, sends it to pi
- pi: estimates distance 
- iphone: reads distance

---

1. get ipv4 address of `wlan1` interface on pi: `ip -br -4 addr show dev wlan1`
2. copy files onto pi: `scp pi/check-link.sh pi/ranging.py pi@10.0.0.56:wifi-ranging/`
3. open new terminal instance and ssh into pi: `ssh -4 pi@10.0.0.56`
4. in pi ssh start the service and copy the generated password:

```sh
unit="wifi-ranging-live-$(date +%s)"
sudo systemd-run --unit="$unit" /bin/bash \
  "$HOME/wifi-ranging/check-link.sh" 10.0.0.56 --serve
sleep 5
sudo journalctl -u "$unit" -o cat -n 12 --no-pager
```

5. join `Pi-Ranging-Test` on mac
6. keep mac ~1m away from pi, run `mac/report-rssi.sh`
7. read values at `http://10.0.0.56:8765/reading`
8. when done, kill script on mac, and stop service in pi ssh:

```sh
sudo systemctl stop 'wifi-ranging-live-*.service' \
  'wifi-ranging-check*.service' 'wifi-ranging-ping*.service'
```