"""Exercise launchd and the renewal paths without touching Xcode, a phone or the real state."""
import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("pods_ios", Path(__file__).with_name("pods-ios.py"))
pods = importlib.util.module_from_spec(spec)
spec.loader.exec_module(pods)
DAY = 86400
NOW = 1_800_000_000


class RefreshTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.replace(pods, "STATE", root)
        self.replace(pods, "REPORTS", root / "reports").mkdir()
        self.replace(pods, "AGENT", root / "job.plist")
        self.replace(pods, "CONFIG", root / "ios.env").write_text("TEAM=test\nDEVICE=phone\n")
        self.replace(pods, "PROFILE_DIRS", [])
        self.replace(pods, "APP", root / "Pods.app")
        self.clock = self.replace(pods.time, "time", return_value=NOW)
        self.process = self.replace(pods.subprocess, "run", return_value=subprocess.CompletedProcess([], 0))
        self.notify = self.replace(pods, "notify")
        self.replace(pods, "log")
        pods.write_state(expires=NOW + 7 * DAY, installed_at=NOW - 30, install_id="current")

    def replace(self, obj, name, *args, **kwargs):
        replacement = patch.object(obj, name, *args, **kwargs)
        self.addCleanup(replacement.stop)
        return replacement.start()

    def report(self, client="mine", simulator=False, expires=NOW + 7 * DAY, received=NOW, install_id="current"):
        body = {"app": "Pods-iOS/2", "simulator": simulator,
                "status": {"signingInstallID": install_id, "signingExpiresAt": expires}}
        data = {"client_id": client, "received_at": received, "report": body}
        (pods.REPORTS / (client + ".json")).write_text(json.dumps(data))

    def test_calendar_runs_on_login_and_catches_up_after_sleep(self):
        pods.command_schedule()
        job = plistlib.loads(pods.AGENT.read_bytes())
        self.assertEqual(job["StartCalendarInterval"], {"Minute": 0})
        self.assertNotIn("StartInterval", job)
        self.assertTrue(job["RunAtLoad"])
        self.assertEqual(job["ProgramArguments"][-1], "refresh")

    def test_empty_account_list_warns_once_without_a_build_and_retries_if_notification_fails(self):
        self.process.return_value.stdout = plistlib.dumps({"provider": []})
        self.notify.side_effect = [subprocess.CalledProcessError(1, "osascript"), None, None]
        pods.command_refresh(False)
        pods.command_refresh(False)
        pods.command_refresh(False)
        self.assertEqual(self.notify.call_count, 2)
        self.assertIn("Apple Accounts", self.notify.call_args.args[0])
        self.clock.return_value += DAY
        pods.command_refresh(False)
        self.assertEqual(self.notify.call_count, 3)
        self.assertFalse(any("xcodebuild" in call.args[0] for call in self.process.call_args_list))

    def test_unknown_account_preferences_do_not_raise_a_false_alarm(self):
        self.report()
        self.process.side_effect = subprocess.CalledProcessError(1, "defaults")
        build = self.replace(pods, "build", return_value=(NOW + 7 * DAY, "probe"))
        pods.command_refresh(False)
        pods.command_refresh(False)
        build.assert_called_once_with("test", probe=True)
        self.notify.assert_not_called()

    def test_loss_of_preferences_bypasses_daily_cooldown_once(self):
        self.replace(pods, "xcode_account_missing", side_effect=[False, None, None])
        build = self.replace(pods, "build", side_effect=pods.SignInRequired(pods.SIGN_IN))
        pods.write_state(last_probe_at=NOW - 20)
        pods.command_refresh(False)
        build.assert_not_called()
        pods.command_refresh(False)
        pods.command_refresh(False)
        build.assert_called_once_with("test", probe=True)
        self.notify.assert_called_once_with(pods.SIGN_IN)

    def test_network_still_asleep_does_not_consume_provisioning_check(self):
        self.replace(pods, "xcode_account_missing", side_effect=[None, False, False])
        build = self.replace(pods, "build", side_effect=[pods.Failure("offline"), pods.SignInRequired(pods.SIGN_IN)])
        pods.command_refresh(False)
        self.assertTrue(pods.read_state()["probe_pending"])
        self.clock.return_value += 3600
        pods.command_refresh(False)
        pods.command_refresh(False)
        self.assertEqual(build.call_count, 2)
        self.assertFalse(pods.read_state()["probe_pending"])
        self.notify.assert_called_once_with(pods.SIGN_IN)

    def test_known_sign_out_warns_before_a_due_build_times_out(self):
        pods.write_state(expires=NOW + 4 * DAY)
        self.replace(pods, "xcode_account_missing", return_value=True)

        def timeout(team):
            self.notify.assert_called_once_with(pods.SIGN_IN)
            raise subprocess.TimeoutExpired("xcodebuild", 30)

        self.replace(pods, "build", side_effect=timeout)
        with self.assertRaises(SystemExit):
            pods.command_refresh(False)
        self.assertEqual(pods.read_state()["expires"], NOW + 4 * DAY)

    def test_account_error_outside_log_tail_warns_immediately_and_preserves_installed_deadline(self):
        self.replace(pods, "xcode_account_missing", return_value=False)
        pods.write_state(expires=NOW + 4 * DAY, warned_at=NOW - 10)
        self.process.return_value = subprocess.CompletedProcess([], 65,
            "error: No Accounts: Add a new account in Accounts settings.\n" + "detail\n" * 40, "")
        with self.assertRaises(SystemExit):
            pods.command_refresh(False)
        self.notify.assert_called_once_with(pods.SIGN_IN)
        self.assertEqual(pods.read_state()["expires"], NOW + 4 * DAY)
        self.assertEqual(pods.read_state()["last_error"], pods.SIGN_IN)

    def test_four_day_retry_resets_failure_and_waits_for_the_phone(self):
        build = self.replace(pods, "build", return_value=(NOW + 7 * DAY, "next"))
        install = self.replace(pods, "install", side_effect=[pods.Failure("offline"), None])
        self.replace(pods, "xcode_account_missing", return_value=False)
        self.replace(pods, "app_status", return_value=None)
        pods.write_state(expires=NOW + 4 * DAY + 1, account_warned_at=NOW - 15)
        pods.command_refresh(False)
        build.assert_not_called()
        self.clock.return_value += 1
        with self.assertRaises(SystemExit):
            pods.command_refresh(False)
        self.assertEqual(pods.read_state()["last_error"], "offline")
        self.notify.assert_not_called()
        self.clock.return_value += 3600
        pods.command_refresh(False)
        self.assertEqual(install.call_count, 2)
        state = pods.read_state()
        self.assertEqual(state["expires"], NOW + 7 * DAY)
        self.assertIsNone(state["last_error"])
        self.assertEqual(state["account_warned_at"], 0)
        self.assertEqual(state["confirmation"], "pending")
        self.assertEqual(state["install_id"], "next")
        self.report(received=NOW + 3700, install_id="next")
        self.clock.return_value += 3600
        pods.command_refresh(False)
        self.assertEqual(pods.read_state()["confirmation"], "confirmed")
        self.assertEqual(install.call_count, 2)

    def test_expired_session_with_listed_account_is_caught_by_daily_check_without_install(self):
        self.report()
        self.replace(pods, "xcode_account_missing", return_value=False)
        build = self.replace(pods, "build", side_effect=pods.SignInRequired(pods.SIGN_IN))
        install = self.replace(pods, "install")
        self.clock.return_value += DAY
        pods.command_refresh(False)
        self.clock.return_value += 3600
        pods.command_refresh(False)
        build.assert_called_once_with("test", probe=True)
        install.assert_not_called()
        self.notify.assert_called_once_with(pods.SIGN_IN)
        self.assertEqual(pods.read_state()["expires"], NOW + 7 * DAY)

    def test_daily_probe_isolates_products_and_restores_profile_on_failure(self):
        profiles = pods.STATE / "Profiles"
        profiles.mkdir()
        self.replace(pods, "PROFILE_DIRS", [profiles])
        cached = profiles / "pods.mobileprovision"
        cached.write_bytes(b"last profile")
        self.replace(pods, "profile", return_value={"Entitlements": {"application-identifier": "test.dev.mcgiv.pods"}})
        pods.APP.mkdir()
        self.process.return_value = subprocess.CompletedProcess([], 65, "Your session has expired", "")
        with self.assertRaises(pods.SignInRequired):
            pods.build("test", probe=True)
        args = self.process.call_args.args[0]
        self.assertNotEqual(Path(args[args.index("-derivedDataPath") + 1]), pods.STATE / "DerivedData")
        self.assertTrue(pods.APP.exists())
        self.assertEqual(cached.read_bytes(), b"last profile")

    def test_first_locked_install_verifies_over_https_even_with_another_phone_using_the_same_name(self):
        self.replace(pods, "xcode_account_missing", return_value=False)
        self.replace(pods, "app_status", return_value=None)
        self.replace(pods, "build", return_value=(NOW + 7 * DAY, "new-id"))
        install = self.replace(pods, "install")
        pods.write_state(install_id=None)
        pods.command_refresh(True)
        self.report(client="old", expires=NOW + DAY, received=NOW + 50, install_id="previous")
        pods.command_refresh(False)
        self.assertEqual(pods.read_state()["confirmation"], "pending")
        self.report(client="new", received=NOW - 2, install_id="new-id")
        pods.command_refresh(False)
        self.assertEqual(pods.read_state()["confirmation"], "confirmed")
        install.assert_called_once_with("phone")

    def test_shorter_phone_deadline_advances_retry_even_if_report_later_unavailable(self):
        self.replace(pods, "xcode_account_missing", return_value=False)
        self.report(expires=NOW + DAY)
        self.replace(pods, "app_status", return_value=None)
        self.replace(pods, "build", return_value=(NOW + 7 * DAY, "next"))
        install = self.replace(pods, "install", side_effect=[pods.Failure("offline"), None])
        with self.assertRaises(SystemExit):
            pods.command_refresh(False)
        self.assertEqual(pods.read_state()["reported_expiry"], NOW + DAY)
        (pods.REPORTS / "mine.json").unlink()
        self.clock.return_value += 3600
        pods.command_refresh(False)
        self.assertEqual(install.call_count, 2)
        self.assertIsNone(pods.read_state()["reported_expiry"])

    def test_only_fresh_matching_real_phone_can_verify_and_mismatch_never_extends_deadline(self):
        self.replace(pods, "xcode_account_missing", return_value=False)
        pods.write_state(confirmation="pending")
        self.report(client="other", received=NOW + 1, install_id="other-build")
        for invalid in ({"simulator": True}, {"install_id": "old-build", "received": NOW - 60},
                        {"expires": 0}, {"expires": "bad"}):
            self.report(**invalid)
            pods.command_refresh(False)
            self.assertEqual(pods.read_state()["confirmation"], "pending")
        self.notify.assert_not_called()
        self.report(expires=NOW + 10 * DAY)
        pods.command_refresh(False)
        pods.command_refresh(False)
        self.notify.assert_called_once()
        self.assertEqual(pods.read_state()["confirmation"], "mismatch")
        self.assertEqual(pods.read_state()["expires"], NOW + 7 * DAY)
        self.report()
        pods.command_refresh(False)
        self.assertEqual(pods.read_state()["confirmation"], "confirmed")


if __name__ == "__main__":
    unittest.main()
