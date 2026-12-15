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
