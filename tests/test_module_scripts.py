"""Integration checks for Android shell configuration and ko preparation.

These tests do not compile or load a kernel module. Real kernel builds run
in the GitHub Actions GKI matrix; device validation is still required.
"""

import itertools
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


@unittest.skipUnless(BASH, "bash is required to exercise the device scripts")
class ModuleScriptsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="opensesame-test-")
        self.addCleanup(self.tmp.cleanup)
        self.moddir = Path(self.tmp.name)
        self.env = os.environ.copy()
        self.env["TEST_MODDIR"] = self.moddir.as_posix()
        self.env["TEST_COMMON"] = (ROOT / "module/common.sh").as_posix()

    def shell(self, command, ok=True):
        script = 'MODDIR="$TEST_MODDIR"\n. "$TEST_COMMON"\nBB=""\n' + command
        result = subprocess.run(
            [BASH, "-c", script], env=self.env, cwd=ROOT,
            capture_output=True, text=True, encoding="utf-8",
        )
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def config(self, text):
        (self.moddir / "config.conf").write_text(text, encoding="utf-8")

    def observer_shell(self, values, command="defend_state", target=True, loaded=True):
        params = self.moddir / "state" / "parameters"
        params.mkdir(parents=True, exist_ok=True)
        for name, value in values.items():
            (params / name).write_text(str(value), encoding="utf-8")
        return self.shell("\n".join([
            f"loaded() {{ return {0 if loaded else 1}; }}",
            f"target_loaded() {{ return {0 if target else 1}; }}",
            'module_value() { cat "$MODDIR/state/$1" 2>/dev/null; }',
            command,
        ]))

    def test_device_log_snapshot_is_reported_as_target_unobserved(self):
        # Real report: target is live, switch Y, seen/blocked/missed all zero.
        result = self.observer_shell({"hooks_defend": "Y", "hooks_defend_seen": "0"})
        self.assertEqual(result.stdout.strip(), "target_unobserved")

    def test_observer_state_distinguishes_coverage_from_enabled_switch(self):
        defaults = {"hooks_defend": "Y", "hooks_defend_watching": "1",
                    "hooks_defend_covered": "0", "hooks_defend_seen": "0",
                    "hooks_defend_error": "0", "hooks_defend_raced": "0"}
        scenarios = [
            ({}, False, "waiting"),
            ({"hooks_defend_preexisting": "1"}, True, "target_unobserved"),
            ({"hooks_defend_raced": "1"}, True, "incomplete"),
            ({"hooks_defend_covered": "1", "hooks_defend_seen": "1"}, True, "observed_no_requests"),
            ({"hooks_defend_covered": "1", "hooks_defend_seen": "1", "hooks_defend_session_blocked": "3"}, True, "requests_disabled"),
            ({"hooks_defend_watching": "0"}, True, "unavailable"),
            ({"hooks_defend_error": "-22", "hooks_defend": "N"}, True, "error"),
            ({"hooks_defend": "N"}, True, "disabled"),
        ]
        for changes, target, expected in scenarios:
            with self.subTest(expected=expected):
                values = {**defaults, "hooks_defend_session_blocked": "0", **changes}
                result = self.observer_shell(values, target=target)
                self.assertEqual(result.stdout.strip(), expected)

    def test_late_results_work_without_early_observer_coverage(self):
        defaults = {"hooks_defend": "Y", "hooks_defend_watching": "0",
                    "hooks_defend_error": "-22", "hooks_defend_covered": "0",
                    "hooks_defend_late_targets": "12", "hooks_defend_late_error": "0",
                    "hooks_defend_late_ready": "1", "hooks_defend_late_disabled": "0"}
        cases = [
            ({"hooks_defend_late_disabled": "2"}, True, "late_requests_disabled"),
            ({"hooks_defend_late_disabled": "2", "hooks_defend_late_error": "-28"}, True, "late_requests_disabled"),
            ({}, True, "late_no_matches"),
            ({"hooks_defend_late_error": "-95"}, True, "late_error"),
            ({"hooks_defend_late_ready": "0"}, True, "late_pending"),
            ({"hooks_defend_late_ready": "0"}, False, "waiting"),
        ]
        for changes, target, expected in cases:
            with self.subTest(expected=expected, target=target):
                result = self.observer_shell({**defaults, **changes}, target=target)
                self.assertEqual(result.stdout.strip(), expected)

    def test_status_exposes_late_metrics_for_a_preexisting_target(self):
        values = {"hooks_defend": "Y", "hooks_defend_preexisting": "1",
                  "hooks_defend_late_ready": "1", "hooks_defend_late_disabled": "3",
                  "hooks_defend_late_error": "0", "hooks_defend_late_symbols": "8"}
        result = self.observer_shell(values, command="observer_status_output")
        self.assertIn("hooks_defend_state=late_requests_disabled", result.stdout)
        self.assertIn("hooks_defend_late_disabled=3", result.stdout)
        self.assertIn("hooks_defend_late_symbols=8", result.stdout)
        self.assertIn("hooks_defend_late_candidates=unknown", result.stdout)

    def test_runtime_snapshot_keeps_evidence_after_live_log_overwrite(self):
        values = {"hooks_defend": "Y", "hooks_defend_seen": "0"}
        result = self.observer_shell(values, command='''
dmesg() { printf '%s\\n' '[1.000] hooks_defend: init' '[3.000] opensesame: ready'; }
record_runtime_status
dmesg() { echo '[900.000] unrelated late message'; }
record_runtime_status
''')
        self.assertIn("未覆盖其初始化", result.stdout)
        snapshot = (self.moddir / "runtime-state.txt").read_text(encoding="utf-8")
        self.assertIn("hooks_defend_state=target_unobserved", snapshot)
        self.assertIn("hooks_defend_watch_ms=unknown", snapshot)
        self.assertIn("running_version=unknown", snapshot)
        saved = (self.moddir / "runtime-kernel.log").read_text(encoding="utf-8")
        self.assertIn("hooks_defend: init", saved)
        self.assertNotIn("unrelated late message", saved)

    def run_service(self, stub):
        (self.moddir / "common.sh").write_text(stub, encoding="utf-8", newline="\n")
        service = self.moddir / "service.sh"
        service.write_bytes((ROOT / "module/service.sh").read_bytes())
        result = subprocess.run([BASH, service.as_posix()], env=self.env,
                                capture_output=True, text=True, encoding="utf-8", timeout=15)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        return result

    def test_service_records_external_loader_even_when_autostart_is_off(self):
        self.run_service('''
loaded() { return 0; }
record_runtime_status() { echo recorded > "$MODDIR/recorded"; }
config_get() { return 99; }
''')
        self.assertTrue((self.moddir / "recorded").exists())

    def test_delayed_service_does_not_load_again_after_external_loader_finishes(self):
        self.run_service('''
loaded() {
    if [ -f "$MODDIR/checked" ]; then return 0; fi
    touch "$MODDIR/checked"; return 1
}
config_get() { echo 1; }
any_feature_enabled() { return 0; }
sleep() { :; }
acquire_lock() { :; }
release_lock() { :; }
record_runtime_status() { echo recorded > "$MODDIR/recorded"; }
load_ko() { echo duplicate > "$MODDIR/duplicate-load"; return 99; }
''')
        self.assertTrue((self.moddir / "recorded").exists())
        self.assertFalse((self.moddir / "duplicate-load").exists())

    def test_observer_status_preserves_unknown_values(self):
        result = self.observer_shell({"hooks_defend": "Y", "hooks_defend_seen": "1"},
                                     command="observer_status_output")
        self.assertIn("hooks_defend_state=legacy_unknown", result.stdout)
        self.assertIn("hooks_defend_preexisting=unknown", result.stdout)
        self.assertIn("hooks_defend_error=unknown", result.stdout)

    def test_missing_configuration_enables_features_but_not_autostart(self):
        result = self.shell('feature_args; printf "\\nauto_start=%s\\n" "$(config_get auto_start)"')
        self.assertEqual(
            result.stdout.strip().splitlines(),
            ["vermagic=1 crc=1 hooks_defend=1", "auto_start=0"],
        )

    def test_every_switch_is_passed_even_when_off(self):
        for values in itertools.product((0, 1), repeat=3):
            with self.subTest(values=values):
                keys = ("vermagic", "crc", "hooks_defend")
                self.config("".join(f"{k}={v}\n" for k, v in zip(keys, values)))
                expected = " ".join(f"{k}={v}" for k, v in zip(keys, values))
                self.assertEqual(self.shell("feature_args").stdout, expected)
                self.assertEqual(
                    self.shell("any_feature_enabled", ok=False).returncode == 0,
                    any(values),
                )

    def test_existing_explicit_settings_survive_adding_the_new_key(self):
        self.config("vermagic=0\ncrc=0\nauto_start=1\n")
        self.shell("config_set hooks_defend 0")
        self.assertEqual(
            (self.moddir / "config.conf").read_text(encoding="utf-8"),
            "vermagic=0\ncrc=0\nhooks_defend=0\nauto_start=1\n",
        )

    def test_changing_autostart_keeps_default_features_enabled(self):
        self.shell("config_set auto_start 1")
        self.assertEqual(self.shell("feature_args").stdout,
                         "vermagic=1 crc=1 hooks_defend=1")

    def test_old_config_uses_new_feature_default(self):
        self.config("vermagic=0\ncrc=1\nauto_start=0\n")
        self.assertEqual(self.shell("feature_args").stdout,
                         "vermagic=0 crc=1 hooks_defend=1")

    def test_invalid_settings_do_not_modify_saved_configuration(self):
        original = "vermagic=0\ncrc=1\nhooks_defend=0\nauto_start=0\n"
        self.config(original)
        for command in ("config_set hooks_defend bad", "config_set unknown 1"):
            with self.subTest(command=command):
                self.assertNotEqual(self.shell(command, ok=False).returncode, 0)
                self.assertEqual((self.moddir / "config.conf").read_text(encoding="utf-8"),
                                 original)

    def test_load_passes_explicit_zero_values_to_insmod(self):
        self.config("vermagic=0\ncrc=0\nhooks_defend=1\n")
        self.shell('''
select_ko() { KO="test.ko"; }
insmod() { printf '%s\\n' "$@" > "$MODDIR/insmod.args"; }
load_ko
''')
        self.assertEqual((self.moddir / "insmod.args").read_text().splitlines(),
                         ["test.ko", "vermagic=0", "crc=0", "hooks_defend=1"])

    def test_all_off_rejects_load_without_calling_insmod(self):
        self.config("vermagic=0\ncrc=0\nhooks_defend=0\n")
        result = self.shell('''
select_ko() { touch "$MODDIR/selected"; }
insmod() { touch "$MODDIR/insmod-called"; }
load_ko
''', ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse((self.moddir / "selected").exists())
        self.assertFalse((self.moddir / "insmod-called").exists())

    def test_prepare_only_rewrites_modinfo_and_never_loads(self):
        prefix = b"ELF-test\x00vermagic="
        placeholder = b"x" * 120
        suffix = b"\x00other-modinfo\x00payload"
        original = prefix + placeholder + suffix
        ko = self.moddir / "opensesame.ko"
        ko.write_bytes(original)
        (self.moddir / "opensesame.offset").write_text(f"{len(prefix)} 120\n")
        self.shell('''
select_ko() { KO="$MODDIR/opensesame.ko"; KOOFF="$MODDIR/opensesame.offset"; }
device_vermagic() { printf '%s' '6.1.172 SMP preempt mod_unload modversions aarch64 vivo'; }
insmod() { touch "$MODDIR/insmod-called"; return 99; }
prepare_ko
''')
        actual = ko.read_bytes()
        magic = b"6.1.172 SMP preempt mod_unload modversions aarch64 vivo"
        self.assertEqual(len(actual), len(original))
        self.assertEqual(actual[:len(prefix)], prefix)
        self.assertEqual(actual[len(prefix):len(prefix) + len(magic)], magic)
        self.assertEqual(actual[len(prefix) + len(magic):len(prefix) + 121],
                         b"\x00" * (121 - len(magic)))
        self.assertEqual(actual[len(prefix) + 121:], suffix[1:])
        self.assertFalse((self.moddir / "insmod-called").exists())

    def test_prepare_reports_failed_writes(self):
        ko = self.moddir / "opensesame.ko"
        ko.write_bytes(b"vermagic=" + b"x" * 120 + b"\x00")
        (self.moddir / "opensesame.offset").write_text("9 120\n")
        result = self.shell('''
select_ko() { KO="$MODDIR/opensesame.ko"; KOOFF="$MODDIR/opensesame.offset"; }
device_vermagic() { printf '%s' '6.1.172 SMP'; }
dd() {
    case "$*" in *of=*) return 1 ;; esac
    command dd "$@"
}
prepare_ko
''', ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("早期加载 ko 已准备", result.stdout)

    def test_prepare_failure_does_not_modify_ko(self):
        ko = self.moddir / "opensesame.ko"
        ko.write_bytes(b"unchanged")
        result = self.shell('''
select_ko() { KO="$MODDIR/opensesame.ko"; }
device_vermagic() { return 1; }
prepare_ko
''', ok=False)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(ko.read_bytes(), b"unchanged")


if __name__ == "__main__":
    unittest.main()
