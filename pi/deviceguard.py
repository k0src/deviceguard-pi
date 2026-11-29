import math
import time
from collections import deque
from enum import Enum
from statistics import mean


class Mode(Enum):
    IDLE = "idle"
    AWAY = "away"
    ALARM = "alarm"


class Presence(Enum):
    UNKNOWN = "unknown"
    INSIDE = "inside"
    OUTSIDE = "outside"


class AwayPhase(Enum):
    WAITING_FOR_DEPARTURE = "waiting_for_departure"
    WAITING_FOR_RETURN = "waiting_for_return"


class AlarmCause(Enum):
    LEFT_RADIUS = "left_radius"
    SIGNAL_LOST = "signal_lost"


class ModeRejected(ValueError):
    pass


class AlarmController:
    WINDOW_SIZE = 5
    CONFIRMATION_READINGS = 3
    DEFAULT_RADII = (6.0, 10.0)
    SIGNAL_TIMEOUT = 10.0

    def __init__(self, clock=time.monotonic, mode=Mode.IDLE, away_phase=None,
                 alarm_cause=None, radii=DEFAULT_RADII):
        self._clock = clock
        self._last_activity = clock()
        self._distances = deque(maxlen=self.WINDOW_SIZE)
        self._rssi = None
        self._signal_lost = False
        self._mode = Mode(mode)
        self._presence = Presence.UNKNOWN
        self._candidate = None
        self._consecutive = 0
        self._away_phase = AwayPhase(away_phase) if away_phase else None
        self._alarm_cause = AlarmCause(alarm_cause) if alarm_cause else None
        self.set_radii(*radii)

    def set_radii(self, entry, exit):
        error = "Enter an entry radius above zero and a larger exit radius."
        if type(entry) not in (int, float) or type(exit) not in (int, float):
            raise ValueError(error)
        try:
            entry, exit = float(entry), float(exit)
        except OverflowError:
            raise ValueError(error)
        if not 0 < entry < exit or not math.isfinite(exit):
            raise ValueError(error)
        self._entry_meters, self._exit_meters = entry, exit
        self._reset_candidate()

    def set_mode(self, mode):
        mode = Mode(mode)
        if mode is Mode.IDLE:
            self._mode = mode
            self._away_phase = None
            self._alarm_cause = None
            return
        if self._alarm_cause is not None:
            raise ModeRejected("An alarm is active. Select Idle to clear it.")
        if mode is self._mode:
            return
        if mode is Mode.ALARM:
            if self._presence is not Presence.INSIDE or not self._has_fresh_signal():
                raise ModeRejected("The laptop must be confirmed inside with a fresh signal.")
            self._away_phase = None
        else:
            outside = self._presence is Presence.OUTSIDE or self._signal_timed_out()
            self._away_phase = (
                AwayPhase.WAITING_FOR_RETURN if outside else AwayPhase.WAITING_FOR_DEPARTURE
            )
        self._mode = mode

    def record_reading(self, distance_meters, rssi_dbm):
        now = self._clock()
        alarm = self._expire_signal(now)
        if type(distance_meters) not in (int, float) or type(rssi_dbm) is not int:
            return alarm
        try:
            distance = float(distance_meters)
        except OverflowError:
            return alarm
        if not math.isfinite(distance) or distance < 0 or not -127 <= rssi_dbm <= -1:
            return alarm

        self._last_activity = now
        self._signal_lost = False
        self._rssi = rssi_dbm
        self._distances.append(distance)
        return alarm or self._check_distance()

    def tick(self):
        return self._expire_signal(self._clock())

    def status(self):
        return {
            "mode": self._mode.value,
            "presence": self._presence.value,
            "awayPhase": self._away_phase.value if self._away_phase else None,
            "alarmActive": self._alarm_cause is not None,
            "alarmCause": self._alarm_cause.value if self._alarm_cause else None,
            "distanceMeters": mean(self._distances) if self._distances else None,
            "rssiDbm": self._rssi,
            "radii": {"entryMeters": self._entry_meters, "exitMeters": self._exit_meters},
        }

    def _signal_timed_out(self):
        return self._clock() - self._last_activity >= self.SIGNAL_TIMEOUT

    def _has_fresh_signal(self):
        return self._rssi is not None and not self._signal_timed_out()

    def _expire_signal(self, now):
        if self._signal_lost or now - self._last_activity < self.SIGNAL_TIMEOUT:
            return None
        self._signal_lost = True
        self._rssi = None
        self._distances.clear()
        self._reset_candidate()
        return self._set_presence(Presence.OUTSIDE, AlarmCause.SIGNAL_LOST)

    def _reset_candidate(self):
        self._candidate = None
        self._consecutive = 0

    def _check_distance(self):
        if len(self._distances) < self.WINDOW_SIZE:
            return None
        distance = mean(self._distances)
        if distance < self._entry_meters:
            candidate = Presence.INSIDE
        elif distance > self._exit_meters:
            candidate = Presence.OUTSIDE
        else:
            self._reset_candidate()
            return None

        if candidate is self._presence:
            self._reset_candidate()
            return None
        if candidate is not self._candidate:
            self._candidate = candidate
            self._consecutive = 0
        self._consecutive += 1
        if self._consecutive < self.CONFIRMATION_READINGS:
            return None
        self._reset_candidate()
        return self._set_presence(candidate, AlarmCause.LEFT_RADIUS)

    def _set_presence(self, presence, cause):
        if presence is self._presence:
            return None
        self._presence = presence
        if self._mode is Mode.AWAY:
            if presence is Presence.OUTSIDE:
                self._away_phase = AwayPhase.WAITING_FOR_RETURN
            elif self._away_phase is AwayPhase.WAITING_FOR_RETURN:
                self._mode = Mode.ALARM
                self._away_phase = None
        elif self._mode is Mode.ALARM and presence is Presence.OUTSIDE:
            if self._alarm_cause is None:
                self._alarm_cause = cause
                return cause
        return None
