import argparse
import hmac
import json
import os
import re
import select
import shutil
import subprocess
import time
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler, HTTPServer
from types import SimpleNamespace

from deviceguard import Mode, ModeRejected
from deviceguard_ntfy import Ntfy, RemoteBridge, signed_status, valid_command
from deviceguard_service import DeviceGuardService

PORT = 8765
PATH_LOSS_EXPONENT = 2


def estimate_distance(rssi, reference):
    if rssi is None or reference is None:
        return None
    return 10 ** ((reference - rssi) / (10 * PATH_LOSS_EXPONENT))


def read_rssi(interface, peer):
    try:
        output = subprocess.check_output(
            ["iw", "dev", interface, "station", "get", peer],
            stderr=subprocess.DEVNULL,
            timeout=2,
            universal_newlines=True,
        )
    except (subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None

    signal = re.search(r"^\s*signal avg:\s*(-\d+)\b", output, re.MULTILINE)
    if signal is None:
        signal = re.search(r"^\s*signal:\s*(-\d+)\b", output, re.MULTILINE)
    return int(signal.group(1)) if signal else None


class ReadingsHandler(BaseHTTPRequestHandler):
    timeout = 3

    def do_GET(self):
        guard = self.server.guard
        if guard is not None and self.path == "/status":
            self.send_json(guard.status())
            return
        if self.path != "/reading":
            self.send_error(404)
            return

        config = self.server.config
        if guard is not None:
            status = guard.status()
            self.send_json({key: status[key] for key in ("rssiDbm", "distanceMeters")})
            return
        if config.sample_bind:
            rssi, reference, received_at = self.server.readings.latest
            if time.monotonic() - received_at > 5:
                rssi = None
        else:
            rssi = read_rssi(config.interface, config.peer)
            reference = config.reference_rssi
        self.send_json({"rssiDbm": rssi, "distanceMeters": estimate_distance(rssi, reference)})

    def send_json(self, payload, status=200):
        body = json.dumps(payload).encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        if self.path == "/command" and self.server.ntfy is not None:
            self.signed_command()
            return
        if not self.server.accepts_samples:
            self.send_error(404)
            return
        if self.path == "/shutdown" and self.server.shutdown_token:
            self.request_shutdown()
            return
        if self.path == "/mode" and self.server.guard is not None:
            self.change_mode()
            return
        if self.path != "/sample":
            self.send_error(404)
            return

        try:
            payload = self.read_json()
            rssi = payload["rssiDbm"]
            reference = payload["referenceRssiDbm"]
            if any(
                type(value) is not int or not -127 <= value <= -1
                for value in (rssi, reference)
            ):
                raise ValueError("Invalid RSSI")
        except (ValueError, TypeError, KeyError):
            self.send_error(400, "Expected two negative RSSI values in dBm")
            return

        self.server.readings.latest = (rssi, reference, time.monotonic())
        if self.server.guard is not None:
            self.server.guard.record_reading(estimate_distance(rssi, reference), rssi)
        self.send_response(204)
        self.end_headers()

    def request_shutdown(self):
        supplied = self.headers.get("X-DeviceGuard-Shutdown", "").encode("utf-8")
        if not hmac.compare_digest(self.server.shutdown_token, supplied):
            self.send_error(403)
            return
        self.server.readings.stopping = True
        self.send_response(204)
        self.end_headers()

    def read_json(self):
        length = int(self.headers.get("Content-Length", "0"))
        if not 0 < length <= 128:
            raise ValueError("Invalid request length")
        return json.loads(self.rfile.read(length).decode("utf-8"))

    def signed_command(self):
        ntfy = self.server.ntfy
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if not 0 < length <= 4096:
                raise ValueError()
            command = ntfy.verify(self.rfile.read(length).decode("ascii"))
        except ValueError:
            self.send_error(400)
            return
        if not valid_command(command):
            self.send_error(403)
            return
        reply = self.server.guard.run_command(command)
        if reply is None:
            self.send_error(409)
            return
        self.send_json(signed_status(ntfy, reply["status"], command["requestId"], reply["error"]))

    def change_mode(self):
        try:
            mode = Mode(self.read_json()["mode"])
        except (ValueError, TypeError, KeyError):
            self.send_json({"error": "Choose idle, away, or alarm."}, status=400)
            return
        try:
            self.server.guard.set_mode(mode)
        except ModeRejected as error:
            self.send_json({"error": str(error), "status": self.server.guard.status()}, status=409)
            return
        self.send_json(self.server.guard.status())

    def log_message(self, format_string, *args):
        pass


def main():
    parser = argparse.ArgumentParser(
        description="Serve Wi-Fi distance readings to the iPhone."
    )
    parser.add_argument(
        "--bind", required=True, help="IPv4 address of the Pi on the demo network"
    )
    parser.add_argument(
        "--interface", help="Wi-Fi interface when measuring on the Pi"
    )
    parser.add_argument(
        "--peer", help="MAC address of the laptop when measuring on the Pi"
    )
    parser.add_argument(
        "--reference-rssi", type=int, help="RSSI in dBm measured at one meter"
    )
    parser.add_argument(
        "--sample-bind", help="Separate hotspot IP address for RSSI reported by the Mac"
    )
    parser.add_argument("--state-db", help="SQLite file for DeviceGuard alarm state")
    parser.add_argument("--ntfy-config", help="DeviceGuard ntfy pairing file")
    config = parser.parse_args()

    ntfy = None
    if config.ntfy_config:
        if not config.state_db:
            parser.error("--ntfy-config requires --state-db")
        try:
            ntfy = Ntfy.load(config.ntfy_config)
        except (OSError, ValueError, KeyError, TypeError) as exc:
            parser.error("Invalid ntfy configuration: {}".format(exc))

    if not config.sample_bind:
        if config.state_db:
            parser.error("--state-db requires --sample-bind")
        if not config.interface:
            parser.error("--interface is required when measuring on the Pi")
        if not config.peer or not re.fullmatch(
            r"(?:[0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}", config.peer
        ):
            parser.error("--peer must be a MAC address when measuring on the Pi")
        if shutil.which("iw") is None:
            parser.error("The iw command is required when measuring on the Pi.")
    if config.reference_rssi is not None and config.reference_rssi >= 0:
        parser.error("--reference-rssi must be negative")

    readings = SimpleNamespace(latest=(None, None, 0), stopping=False)
    shutdown_token = os.environ.get("DEVICEGUARD_SHUTDOWN_TOKEN", "").encode("ascii")
    with ExitStack() as cleanup:
        guard = None
        if config.state_db:
            guard = DeviceGuardService(
                config.state_db, notifications=ntfy is not None, local_host=config.bind
            )
        if guard is not None:
            cleanup.callback(guard.close)
        servers = []
        for address in filter(None, (config.bind, config.sample_bind)):
            server = HTTPServer((address, PORT), ReadingsHandler)
            cleanup.callback(server.server_close)
            server.config = config
            server.readings = readings
            server.guard = guard
            server.ntfy = ntfy
            server.accepts_samples = address == config.sample_bind
            server.shutdown_token = shutdown_token
            servers.append(server)

        remote = RemoteBridge(ntfy, guard) if ntfy else None
        if remote is not None:
            cleanup.callback(remote.close)
            remote.start()

        print(
            "iPhone readings: http://{}:{}/reading".format(config.bind, PORT),
            flush=True,
        )
        try:
            while True:
                ready, _, _ = select.select(servers, [], [], 1 if guard else None)
                if guard is not None:
                    guard.tick()
                for server in ready:
                    server.handle_request()
                    if readings.stopping:
                        # Let the Mac receive the response before the hotspot is removed.
                        time.sleep(0.5)
                        return
                if remote is not None:
                    remote.step()
        except KeyboardInterrupt:
            pass


if __name__ == "__main__":
    main()
