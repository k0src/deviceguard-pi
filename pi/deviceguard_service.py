import sqlite3
import time
from datetime import datetime, timezone

from deviceguard import AlarmController


class DeviceGuardService:
    def __init__(self, database, clock=time.monotonic, notifications=False, local_host=None):
        self._notifications = notifications
        self._local_host = local_host
        self._database = sqlite3.connect(database)
        self._database.row_factory = sqlite3.Row
        self._database.executescript("""
            CREATE TABLE IF NOT EXISTS controller (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                mode TEXT NOT NULL,
                away_phase TEXT
            );
            CREATE TABLE IF NOT EXISTS alarm_events (
                id INTEGER PRIMARY KEY,
                cause TEXT NOT NULL,
                triggered_at TEXT NOT NULL,
                cleared_at TEXT
            );
            CREATE TABLE IF NOT EXISTS alarm_notifications (
                alarm_id INTEGER PRIMARY KEY,
                delivered_at TEXT
            );
            CREATE TABLE IF NOT EXISTS remote_commands (
                id TEXT PRIMARY KEY,
                expires_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS radii (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                entry_meters REAL NOT NULL,
                exit_meters REAL NOT NULL
            );
        """)
        state = self._database.execute(
            "SELECT mode, away_phase FROM controller WHERE id = 1"
        ).fetchone()
        self._last_alarm = self._read_last_alarm()
        cause = None
        if self._last_alarm is not None and self._last_alarm["clearedAt"] is None:
            cause = self._last_alarm["cause"]
        mode, away_phase = state if state is not None else ("idle", None)
        radii = self._database.execute(
            "SELECT entry_meters, exit_meters FROM radii WHERE id = 1"
        ).fetchone()
        self._controller = AlarmController(
            clock, mode, away_phase, cause,
            radii if radii is not None else AlarmController.DEFAULT_RADII,
        )
        self._saved_state = (mode, away_phase, cause)

    def close(self):
        self._database.close()

    def record_reading(self, distance_meters, rssi_dbm):
        self._controller.record_reading(distance_meters, rssi_dbm)
        with self._database:
            self._save_state()

    def tick(self):
        self._controller.tick()
        with self._database:
            self._save_state()

    def set_mode(self, mode):
        self.tick()
        self._controller.set_mode(mode)
        with self._database:
            self._save_state()

    def run_command(self, command):
        self.tick()
        if command["type"] == "getStatus":
            return {"status": self.status(), "error": None}
        with self._database:
            self._database.execute(
                "DELETE FROM remote_commands WHERE expires_at <= ?", (int(time.time()),)
            )
            inserted = self._database.execute(
                "INSERT OR IGNORE INTO remote_commands (id, expires_at) VALUES (?, ?)",
                (command["requestId"], command["expiresAt"]),
            )
            if not inserted.rowcount:
                return None
            error = None
            try:
                if command["type"] == "setMode":
                    self._controller.set_mode(command["mode"])
                    self._save_state()
                elif command["type"] == "setRadii":
                    self._controller.set_radii(command.get("entryMeters"), command.get("exitMeters"))
                    radii = self._controller.status()["radii"]
                    self._database.execute(
                        "INSERT OR REPLACE INTO radii VALUES (1, ?, ?)",
                        (radii["entryMeters"], radii["exitMeters"]),
                    )
            except ValueError as exc:
                error = str(exc)
        return {"status": self.status(), "error": error}

    def pending_notification(self):
        row = self._database.execute("""
            SELECT e.id, e.cause, e.triggered_at AS triggeredAt
            FROM alarm_notifications n JOIN alarm_events e ON n.alarm_id = e.id
            WHERE n.delivered_at IS NULL ORDER BY e.id LIMIT 1
        """).fetchone()
        return dict(row) if row else None

    def mark_notification_delivered(self, alarm_id):
        with self._database:
            self._database.execute(
                "UPDATE alarm_notifications SET delivered_at = ? WHERE alarm_id = ?",
                (datetime.now(timezone.utc).isoformat(), alarm_id),
            )

    def status(self):
        status = self._controller.status()
        status["lastAlarm"] = dict(self._last_alarm) if self._last_alarm else None
        status["localHost"] = self._local_host
        return status

    def _read_last_alarm(self):
        row = self._database.execute("""
            SELECT id, cause, triggered_at AS triggeredAt, cleared_at AS clearedAt
            FROM alarm_events ORDER BY id DESC LIMIT 1
        """).fetchone()
        return dict(row) if row else None

    def _save_state(self):
        status = self._controller.status()
        state = (status["mode"], status["awayPhase"], status["alarmCause"])
        if state == self._saved_state:
            return

        previous_cause = self._saved_state[2]
        cause = state[2]
        self._database.execute(
            "INSERT OR REPLACE INTO controller (id, mode, away_phase) VALUES (1, ?, ?)",
            state[:2],
        )
        if cause is not None and previous_cause is None:
            event = self._database.execute(
                "INSERT INTO alarm_events (cause, triggered_at) VALUES (?, ?)",
                (cause, datetime.now(timezone.utc).isoformat()),
            )
            if self._notifications:
                self._database.execute(
                    "INSERT INTO alarm_notifications (alarm_id) VALUES (?)", (event.lastrowid,)
                )
        elif cause is None and previous_cause is not None:
            self._database.execute(
                "UPDATE alarm_events SET cleared_at = ? WHERE id = ?",
                (datetime.now(timezone.utc).isoformat(), self._last_alarm["id"]),
            )
        if cause != previous_cause:
            self._last_alarm = self._read_last_alarm()
        self._saved_state = state
