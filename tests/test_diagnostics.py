"""Exercise the diagnostic archive without an Android device or root access."""

import os
from pathlib import Path
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


def shell_path(path):
    if os.name == "nt":
        return subprocess.check_output(
            [BASH, "-c", 'cygpath -u "$1"', "path", str(path)],
            text=True,
        ).strip()
    return str(path)


@unittest.skipUnless(BASH, "bash is required")
class DiagnosticsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="opensesame-diag-test-")
        self.addCleanup(self.tmp.cleanup)
        self.work = Path(self.tmp.name)
        self.bin = self.work / "bin"
        self.bin.mkdir()
        self.out = self.work / "output with spaces"
        self.bootlogs = self.work / "saved boot logs"
        self.bootlogs.mkdir()
        self.env = os.environ.copy()
        self.env["PATH"] = str(self.bin) + os.pathsep + self.env["PATH"]
        self.env["DIAG_TEST_UID"] = "0"
        self.env["DIAG_TEST_BIN"] = shell_path(self.bin)
        self.env["DIAG_TEST_ACTIONS"] = shell_path(self.work / "unexpected-actions")
        self.mock("id", 'if [ "$1" = -u ]; then printf "%s\\n" "$DIAG_TEST_UID"; else echo "uid=0(root) gid=0(root)"; fi')
        self.mock("getprop", 'printf "fixture-%s\\n" "$1"')
        self.mock("dmesg", '''
if [ "$DIAG_TEST_DMESG_FAIL" = 1 ]; then echo "dmesg: Permission denied" >&2; exit 1; fi
printf '%s\n' '[1.000] opensesame: hooks_defend observer ready' '[2.000] hooks_defend: init' '[3.000] module verification failed'
''')
        self.mock("logcat", '''
case " $* " in *" -c "*) echo logcat-clear >> "$DIAG_TEST_ACTIONS"; exit 99 ;; esac
printf '%s\n' 'opensesame fixture logcat'
''')
        self.mock("modinfo", 'printf "%s\\n" "name: hooks_defend" "vermagic: fixture"')
        for name in ("insmod", "rmmod", "mount", "umount"):
            self.mock(name, f'echo {name} >> "$DIAG_TEST_ACTIONS"; exit 99')
        self.script = shell_path(ROOT / "scripts/collect-logs.sh")

    def mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8", newline="\n")
        path.chmod(0o755)

    def collect(self, *args, ok=True):
        result = subprocess.run(
            [BASH, "-c", 'PATH="$DIAG_TEST_BIN:$PATH"; export PATH; . "$0"', self.script, "--output-dir", shell_path(self.out), "--boot-log-dir", shell_path(self.bootlogs), *args],
            env=self.env, capture_output=True, text=True, encoding="utf-8", timeout=60,
        )
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertFalse((self.work / "unexpected-actions").exists())
        return result

    def read_archive(self, extension=".tar.gz"):
        paths = list(self.out.glob("*" + extension))
        self.assertEqual(len(paths), 1)
        self.archive = tarfile.open(paths[0], "r:*")
        self.addCleanup(self.archive.close)
        self.prefix = self.archive.getnames()[0].rstrip("/") + "/"

    def archived(self, name):
        return self.archive.extractfile(self.prefix + name).read()

    def fixture_ko(self):
        path = self.work / "hooks_defend.ko"
        path.write_bytes(b"\x7fELF\x00name=hooks_defend\x00vermagic=fixture\x00")
        return path

    def test_bundle_includes_logs_and_requested_module_without_changing_it(self):
        ko = self.fixture_ko()
        original = ko.read_bytes()
        result = self.collect("--module-file", shell_path(ko))
        self.assertIn("DONE. Send this file:", result.stdout)
        self.read_archive()
        self.assertIn(b"observer ready", self.archived("dmesg-related.txt"))
        self.assertIn(b"hooks_defend: init", self.archived("dmesg.txt"))
        self.assertIn(b"[1.000]", self.archived("dmesg.txt"))
        self.assertIn(b"No modules were loaded/unloaded", self.archived("README.txt"))
        self.assertIn(b"unavailable", self.archived("command-status.tsv"))
        self.assertEqual(self.archived("modules/1-hooks_defend.ko"), original)
        self.assertEqual(ko.read_bytes(), original)

    def test_saved_boot_logs_survive_overwritten_live_dmesg(self):
        boot = self.bootlogs / "dmesg.log"
        original = b"[1.000] hooks_defend: initialized\n[3.000] opensesame: observer ready\n"
        boot.write_bytes(original)
        (self.bootlogs / "dmesg.old.log").write_text("[0.500] hooks_defend: previous boot\n", encoding="utf-8")
        (self.bootlogs / "logcat.log").write_text("unrelated app event\ninsmod: module rejected\n", encoding="utf-8")
        self.mock("dmesg", 'echo "[900.000] later unrelated event"')
        self.collect()
        self.read_archive()
        self.assertEqual(self.archived("ksu-boot-dmesg.txt"), original)
        self.assertIn(b"hooks_defend: initialized", self.archived("ksu-boot-dmesg-related.txt"))
        self.assertIn(b"previous boot", self.archived("ksu-boot-dmesg.old.txt"))
        self.assertIn(b"insmod: module rejected", self.archived("ksu-boot-logcat-related.txt"))
        self.assertNotIn(b"unrelated app event", self.archived("ksu-boot-logcat-related.txt"))
        self.assertNotIn(b"hooks_defend", self.archived("dmesg.txt"))
        self.assertEqual(boot.read_bytes(), original)

    def test_module_copy_can_be_disabled(self):
        ko = self.fixture_ko()
        self.collect("--module-file", shell_path(ko), "--no-module-copy")
        self.read_archive()
        self.assertNotIn(self.prefix + "modules/1-hooks_defend.ko", self.archive.getnames())
        self.assertIn(b"not-requested", self.archived("module-files.tsv"))
        self.assertTrue(self.archived("modules/1-hooks_defend.ko.sha256.txt"))

    def test_unreadable_dmesg_is_recorded_and_does_not_abort_collection(self):
        self.env["DIAG_TEST_DMESG_FAIL"] = "1"
        self.collect()
        self.read_archive()
        self.assertIn(b"Permission denied", self.archived("dmesg.txt"))
        self.assertIn(b"dmesg.txt\t1\n", self.archived("command-status.tsv"))

    def test_nonroot_request_creates_no_output(self):
        self.env["DIAG_TEST_UID"] = "2000"
        result = self.collect(ok=False)
        self.assertEqual(result.returncode, 1)
        self.assertIn("root shell", result.stderr)
        self.assertFalse(self.out.exists())

    def test_plain_tar_fallback_when_gzip_is_unavailable(self):
        real_tar = subprocess.check_output(
            [BASH, "-c", "command -v tar"], text=True,
        ).strip()
        self.mock("tar", f'''case "$1" in -czf) echo "gzip unavailable" >&2; exit 2 ;; esac
exec "{real_tar}" "$@"''')
        result = self.collect()
        self.assertIn("DONE (uncompressed)", result.stdout)
        self.read_archive(".tar")
        self.assertIn(b"opensesame", self.archived("dmesg-related.txt"))

    def test_oversized_module_is_skipped_before_hashing_or_copying(self):
        ko = self.fixture_ko()
        with ko.open("r+b") as stream:
            stream.truncate(16777217)
        self.collect("--module-file", shell_path(ko))
        self.read_archive()
        self.assertIn(b"skipped-size-limit", self.archived("module-files.tsv"))
        self.assertNotIn(self.prefix + "modules/1-hooks_defend.ko", self.archive.getnames())


if __name__ == "__main__":
    unittest.main()
