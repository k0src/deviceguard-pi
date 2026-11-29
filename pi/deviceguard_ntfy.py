import argparse
import base64
import binascii
import hmac
import json
import os
import queue
import re
import sys
import threading
import time
from http.client import HTTPException
from ipaddress import IPv4Address
from urllib.request import Request, urlopen


SERVER = "https://ntfy.sh"
DEFAULT_CONFIG = os.path.join(os.path.dirname(__file__), "deviceguard-ntfy.json")
COMMAND_LIFETIME = 30
TOPIC_PREFIX = re.compile(r"[a-zA-Z0-9_-]{1,44}")
REQUEST_ID = re.compile(r"[0-9a-f]{32}")
SIGNATURE = re.compile(r"[0-9a-f]{64}")


class Ntfy:
    def __init__(self, config, server=SERVER):
        prefix, key = config["topicPrefix"], config["key"]
        if not TOPIC_PREFIX.fullmatch(prefix) or not SIGNATURE.fullmatch(key):
            raise ValueError("Invalid DeviceGuard ntfy pairing")
        self.prefix = prefix
        self.key = bytes.fromhex(key)
        self.server = server

    @classmethod
    def load(cls, path):
        with open(path) as config:
            return cls(json.load(config))

    def sign(self, payload):
        body = base64.b64encode(json.dumps(payload, separators=(",", ":")).encode("utf-8"))
        tag = hmac.new(self.key, body, "sha256").hexdigest()
        return "{}.{}".format(body.decode("ascii"), tag)

    def verify(self, message):
        if not isinstance(message, str) or len(message) > 4096:
            return None
        try:
            body, tag = message.split(".")
            if not SIGNATURE.fullmatch(tag):
                return None
            body = body.encode("ascii")
            expected = hmac.new(self.key, body, "sha256").hexdigest()
            if not hmac.compare_digest(expected, tag):
                return None
            payload = json.loads(base64.b64decode(body, validate=True).decode("utf-8"))
            return payload if isinstance(payload, dict) else None
        except (ValueError, binascii.Error):
            return None

    def topic(self, channel):
        return "{}-alarm-{}".format(self.prefix, channel)

    def _url(self, channel):
        return "{}/{}".format(self.server, self.topic(channel))

    def subscribe(self, channel, timeout=75):
        with urlopen(self._url(channel) + "/json", timeout=timeout) as response:
            for line in response:
                try:
                    event = json.loads(line.decode("utf-8"))
                except ValueError:
                    continue
                if isinstance(event, dict) and event.get("topic") == self.topic(channel):
                    yield event

    def publish(self, channel, message, headers=None):
        options = {"Content-Type": "text/plain; charset=utf-8"}
        if channel != "notifications":
            options["Cache"] = "no"
        if headers:
            options.update(headers)
        request = Request(self._url(channel), data=message.encode("utf-8"), headers=options)
        with urlopen(request, timeout=5):
            pass


def valid_command(command):
    if command is None:
        return False
    expires = command.get("expiresAt")
    request_id = command.get("requestId")
    if (type(expires) is not int or not 0 < expires - int(time.time()) <= COMMAND_LIFETIME + 5
            or not isinstance(request_id, str) or not REQUEST_ID.fullmatch(request_id)):
        return False
    return command.get("type") in ("getStatus", "setRadii") or (
        command.get("type") == "setMode" and command.get("mode") in ("idle", "away", "alarm")
    )


def signed_status(ntfy, status, request_id=None, error=None):
    return ntfy.sign({
        "type": "status", "requestId": request_id, "sentAt": int(time.time()),
        "status": status, "error": error
    })


class RemoteBridge:
    def __init__(self, ntfy, guard):
        self._ntfy = ntfy
        self._guard = guard
        self._commands = queue.Queue(32)
        self._outgoing = queue.Queue(32)
        self._alert_results = queue.Queue()
        self._stopped = threading.Event()
        self._alert_in_flight = False
        self._alert_retry_at = 0
        self._broadcast_state = self._state(guard.status())

    def start(self):
        for worker in (self._receive, self._send):
            threading.Thread(target=worker, daemon=True).start()

    def close(self):
        self._stopped.set()

    def step(self):
        self._schedule_alert()
        for _ in range(8):
            if self._outgoing.full():
                break
            try:
                command = self._commands.get_nowait()
            except queue.Empty:
                break
            if not valid_command(command):
                continue
            reply = self._guard.run_command(command)
            if reply is not None:
                self._send_status(reply["status"], command["requestId"], reply["error"])

        status = self._guard.status()
        state = self._state(status)
        if state != self._broadcast_state and not self._outgoing.full():
            self._send_status(status)
            self._broadcast_state = state

    @staticmethod
    def _state(status):
        return tuple(status[key] for key in ("mode", "presence", "awayPhase", "alarmActive", "radii"))

    def _send_status(self, status, request_id=None, error=None):
        message = signed_status(self._ntfy, status, request_id, error)
        self._outgoing.put_nowait(("status", message, None, None))

    def _schedule_alert(self):
        try:
            alarm_id, delivered = self._alert_results.get_nowait()
        except queue.Empty:
            pass
        else:
            self._alert_in_flight = False
            if delivered:
                self._guard.mark_notification_delivered(alarm_id)
            else:
                self._alert_retry_at = time.monotonic() + 15

        if self._alert_in_flight or time.monotonic() < self._alert_retry_at or self._outgoing.full():
            return
        alarm = self._guard.pending_notification()
        if alarm is None:
            return
        reason = ("The laptop left the protected radius." if alarm["cause"] == "left_radius"
                  else "The laptop's Wi-Fi signal was lost.")
        message = "{} Alarm #{}.".format(reason, alarm["id"])
        headers = {"Title": "DeviceGuard alarm", "Priority": "high", "Tags": "warning"}
        self._outgoing.put_nowait(("notifications", message, headers, alarm["id"]))
        self._alert_in_flight = True

    def _receive(self):
        retry = 1
        while not self._stopped.is_set():
            try:
                for event in self._ntfy.subscribe("commands"):
                    if self._stopped.is_set():
                        return
                    if event.get("event") == "open":
                        retry = 1
                        print("DeviceGuard ntfy connected.", flush=True)
                    if event.get("event") != "message":
                        continue
                    command = self._ntfy.verify(event.get("message"))
                    if valid_command(command):
                        try:
                            self._commands.put_nowait(command)
                        except queue.Full:
                            pass
            except (OSError, HTTPException, ValueError) as exc:
                print("DeviceGuard ntfy subscription: {}".format(exc), file=sys.stderr, flush=True)
            self._stopped.wait(retry)
            retry = min(30, retry * 2)

    def _send(self):
        while not self._stopped.is_set():
            try:
                channel, message, headers, alarm_id = self._outgoing.get(timeout=1)
            except queue.Empty:
                continue
            delivered = False
            try:
                self._ntfy.publish(channel, message, headers)
                delivered = True
            except (OSError, HTTPException, ValueError) as exc:
                print("DeviceGuard ntfy {}: {}".format(channel, exc), file=sys.stderr, flush=True)
            if alarm_id is not None:
                self._alert_results.put((alarm_id, delivered))


def setup(path, prefix):
    config = {
        "topicPrefix": prefix or "deviceguard-" + os.urandom(16).hex(),
        "key": os.urandom(32).hex(),
    }
    ntfy = Ntfy(config)
    try:
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    except FileExistsError:
        return Ntfy.load(path)
    with os.fdopen(descriptor, "w") as file:
        json.dump(config, file)
        file.write("\n")
    return ntfy


def request_status(ntfy, mode=None):
    subscription = ntfy.subscribe("status", timeout=12)
    deadline = time.monotonic() + 15
    try:
        if next(subscription, {}).get("event") != "open":
            raise ValueError("The ntfy status stream did not open.")
        request_id = os.urandom(16).hex()
        command = {"type": "getStatus", "requestId": request_id,
                   "expiresAt": int(time.time()) + COMMAND_LIFETIME}
        if mode is not None:
            command.update(type="setMode", mode=mode)
        ntfy.publish("commands", ntfy.sign(command))
        for event in subscription:
            if time.monotonic() >= deadline:
                break
            if event.get("event") != "message":
                continue
            reply = ntfy.verify(event.get("message"))
            if reply and reply.get("type") == "status" and reply.get("requestId") == request_id:
                return reply
    finally:
        subscription.close()
    raise ValueError("No DeviceGuard reply. Check that the Pi is connected to ntfy.")


def main():
    parser = argparse.ArgumentParser(description="Set up or test the DeviceGuard ntfy connection.")
    parser.add_argument("--config", default=DEFAULT_CONFIG)
    actions = parser.add_subparsers(dest="action")
    setup_parser = actions.add_parser("setup")
    setup_parser.add_argument("topic_prefix", nargs="?")
    pairing_parser = actions.add_parser("pairing")
    pairing_parser.add_argument("--host", help="Pi IPv4 address if running outside SSH")
    actions.add_parser("status")
    mode_parser = actions.add_parser("mode")
    mode_parser.add_argument("mode", choices=("idle", "away", "alarm"))
    args = parser.parse_args()
    if args.action is None:
        parser.error("Choose setup, pairing, status, or mode.")
    try:
        if args.action == "setup":
            ntfy = setup(args.config, args.topic_prefix)
            print("Notification topic: " + ntfy.topic("notifications"))
            return 0
        ntfy = Ntfy.load(args.config)
        if args.action == "pairing":
            connection = os.environ.get("SSH_CONNECTION", "").split()
            host = args.host or (connection[2] if len(connection) == 4 else None)
            if host is None:
                raise ValueError("Run through IPv4 SSH or pass --host with the Pi's home-network IPv4 address.")
            print(json.dumps({"topicPrefix": ntfy.prefix, "key": ntfy.key.hex(),
                              "localHost": str(IPv4Address(host))}))
            return 0
        reply = request_status(ntfy, getattr(args, "mode", None))
    except (OSError, HTTPException, ValueError, KeyError, TypeError) as exc:
        parser.exit(1, "DeviceGuard: {}\n".format(exc))
    print(json.dumps(reply["status"]))
    if reply["error"]:
        print(reply["error"], file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
