import unittest

from deviceguard import AlarmCause, AlarmController, Mode, ModeRejected


class AlarmControllerTests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.controller = AlarmController(clock=lambda: self.now, radii=(3, 5))

    def sample(self, distance):
        self.now += 1
        return self.controller.record_reading(distance, -50)

    def samples(self, distance, count=7):
        alarms = []
        for _ in range(count):
            alarm = self.sample(distance)
            if alarm is not None:
                alarms.append(alarm)
        return alarms

    def test_idle_monitors_without_arming_or_triggering(self):
        self.assertEqual(self.controller.status()["mode"], "idle")
        self.assertEqual(self.controller.status()["presence"], "unknown")
        self.assertEqual(self.samples(2), [])
        self.assertEqual(self.controller.status()["presence"], "inside")
        self.assertEqual(self.samples(9), [])
        self.assertEqual(self.controller.status()["presence"], "outside")
        self.assertFalse(self.controller.status()["alarmActive"])

    def test_full_window_and_three_samples_are_required(self):
        self.samples(2, count=6)
        self.assertEqual(self.controller.status()["presence"], "unknown")
        self.controller.tick()
        self.assertEqual(self.controller.status()["presence"], "unknown")
        self.sample(2)
        self.assertEqual(self.controller.status()["presence"], "inside")

    def test_buffer_retains_presence_and_resets_confirmation(self):
        self.samples(2)
        self.samples(3)
        self.samples(5)
        self.assertEqual(self.controller.status()["presence"], "inside")
        self.samples(4)
        self.sample(10)
        self.sample(2)
        self.samples(20, count=2)
        self.assertEqual(self.controller.status()["presence"], "inside")
        self.sample(20)
        self.assertEqual(self.controller.status()["presence"], "outside")
        self.samples(3, count=8)
        self.assertEqual(self.controller.status()["presence"], "outside")

    def test_arm_rejects_unknown_outside_and_stale_signal(self):
        with self.assertRaises(ModeRejected):
            self.controller.set_mode(Mode.ALARM)
        self.samples(9)
        with self.assertRaises(ModeRejected):
            self.controller.set_mode(Mode.ALARM)
        self.samples(2)
        self.now += 10
        with self.assertRaises(ModeRejected):
            self.controller.set_mode(Mode.ALARM)
        self.assertEqual(self.controller.status()["mode"], "idle")

    def test_away_selected_inside_waits_for_departure_then_arms_on_return(self):
        self.samples(2)
        self.controller.set_mode(Mode.AWAY)
        self.assertEqual(self.controller.status()["awayPhase"], "waiting_for_departure")
        self.assertEqual(self.samples(2), [])
        self.assertEqual(self.controller.status()["mode"], "away")
        self.assertEqual(self.samples(9), [])
        self.assertEqual(self.controller.status()["awayPhase"], "waiting_for_return")
        self.controller.set_mode(Mode.AWAY)
        self.assertEqual(self.samples(2), [])
        self.assertEqual(self.controller.status()["mode"], "alarm")
        self.assertIsNone(self.controller.status()["awayPhase"])

    def test_away_selected_outside_waits_for_return(self):
        self.samples(9)
        self.controller.set_mode(Mode.AWAY)
        self.assertEqual(self.controller.status()["awayPhase"], "waiting_for_return")
        self.assertEqual(self.samples(2), [])
        self.assertEqual(self.controller.status()["mode"], "alarm")

    def test_alarm_latches_once_and_only_idle_clears_it(self):
        self.samples(2)
        self.controller.set_mode(Mode.ALARM)
        self.assertEqual(self.samples(9), [AlarmCause.LEFT_RADIUS])
        self.assertEqual(self.samples(2), [])
        self.assertEqual(self.samples(9), [])
        self.assertTrue(self.controller.status()["alarmActive"])
        with self.assertRaises(ModeRejected):
            self.controller.set_mode(Mode.AWAY)
        self.controller.set_mode(Mode.IDLE)
        self.assertFalse(self.controller.status()["alarmActive"])
        self.assertIsNone(self.controller.status()["alarmCause"])

    def test_signal_loss_triggers_at_ten_seconds_and_clears_telemetry(self):
        self.samples(2)
        self.controller.set_mode(Mode.ALARM)
        self.now += 9
        self.assertIsNone(self.controller.record_reading(float("nan"), -50))
        self.assertEqual(self.controller.status()["distanceMeters"], 2)
        self.now += 1
        self.assertEqual(self.controller.tick(), AlarmCause.SIGNAL_LOST)
        status = self.controller.status()
        self.assertEqual(status["presence"], "outside")
        self.assertIsNone(status["distanceMeters"])
        self.assertIsNone(status["rssiDbm"])
        self.assertIsNone(self.controller.tick())
        self.samples(2, count=6)
        self.assertEqual(self.controller.status()["presence"], "outside")
        self.sample(2)
        self.assertEqual(self.controller.status()["presence"], "inside")
        self.assertEqual(self.controller.status()["alarmCause"], "signal_lost")

    def test_reading_after_signal_timeout_still_triggers_alarm(self):
        self.samples(2)
        self.controller.set_mode(Mode.ALARM)
        self.now += 9
        self.assertEqual(self.sample(2), AlarmCause.SIGNAL_LOST)
        self.assertEqual(self.controller.status()["presence"], "outside")

    def test_updated_radii_apply_to_future_confirmed_readings(self):
        self.samples(7)
        self.assertEqual(self.controller.status()["presence"], "outside")
        self.controller.set_radii(8, 12)
        self.samples(7)
        self.assertEqual(self.controller.status()["presence"], "inside")
        self.controller.set_mode(Mode.ALARM)
        self.assertEqual(self.samples(10), [])
        self.assertEqual(self.samples(14), [AlarmCause.LEFT_RADIUS])
        with self.assertRaises(ValueError):
            self.controller.set_radii(12, 8)
        self.assertTrue(self.controller.status()["alarmActive"])
        self.assertEqual(self.controller.status()["radii"], {"entryMeters": 8, "exitMeters": 12})


if __name__ == "__main__":
    unittest.main()
