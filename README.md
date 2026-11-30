# DeviceGuard

The Pi runs the controller, estimates distance from the Mac's RSSI samples, and records alarm events. The Mac measures the Pi hotspot's signal. The iPhone stays on regular Wi-Fi and uses the Pi's HTTP API for readings and controls. Away from home Wi-Fi, DeviceGuard uses ntfy. The ntfy Home Screen app delivers lock-screen alerts.

## Start DeviceGuard

Plug the USB Wi-Fi adapter into the Pi. Start with the Pi and Mac on your regular network and the Mac about one meter from the Pi. From the project folder on the Mac, run:

```bash
./start.sh [pi@PI_IP]
```

The script connects to the Pi, updates and starts the controller, chooses a free hotspot subnet, joins **Pi-Ranging-Test** on the Mac, and starts RSSI reporting. Enter your password if SSH or macOS asks. If the script can't find `raspberrypi.local`, enter your Pi's address or SSH hostname when it prompts. If macOS blocks the automatic join, the script shows the Wi-Fi name and password and resumes after you join in the Wi-Fi menu.

Leave the terminal running while monitoring. Press **Return** in that terminal to stop the Pi service and RSSI reporting. This turns off the hotspot, then the Mac attempts to rejoin its previous Wi-Fi and forget **Pi-Ranging-Test**.

## Pair the iPhone once

1. Open `iPhone/UWB.xcodeproj` in Xcode, select the iPhone, and press **Run**.
2. If DeviceGuard needs pairing, use `./start.sh --pair` as the startup command. It also copies the Pi's pairing JSON to the Mac clipboard. Use Universal Clipboard to paste it in **DeviceGuard → Pair with Pi**, then allow Local Network access.
3. For lock-screen alerts, subscribe the ntfy Home Screen app to the notification topic printed by the startup script.

## Check it works

1. Once the Mac prints `Sent ... dBm`, open DeviceGuard on the iPhone while it is on regular Wi-Fi. Confirm that RSSI and distance update.
2. The Pi defaults to a **6 m entry radius** and a **10 m exit radius**. Change them in the app settings if needed. The Pi keeps its previous presence state between the two radii and saves your settings.
3. When the app shows **Inside area**, select **Alarm**. Move the Mac out of range while DeviceGuard is running. The Pi triggers the alarm after about ten seconds without samples. Tap **Disable alarm** to clear it.
