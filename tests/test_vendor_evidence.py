# Exercise vendor evidence collection against fixture partitions without root.

import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
BASH = shutil.which("bash")


def shell_path(path):
    if os.name == "nt":
        return subprocess.check_output([BASH, "-c", 'cygpath -u "$1"', "path", str(path)], text=True).strip()
    return str(path)


@unittest.skipUnless(BASH, "bash is required")
class VendorEvidenceTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="opensesame-vendor-test-")
        self.addCleanup(self.tmp.cleanup)
        self.work = Path(self.tmp.name)
        self.bin = self.work / "bin"
        self.bin.mkdir()
        self.blocks = self.work / "partitions"
        self.blocks.mkdir()
        self.modules = self.work / "modules"
        self.modules.mkdir()
        self.out = self.work / "output with spaces"
        self.env = os.environ.copy()
        self.env.update({
            "VENDOR_TEST_BIN": shell_path(self.bin),
            "VENDOR_TEST_OUT": shell_path(self.out),
            "VENDOR_TEST_UID": "0", "VENDOR_TEST_SLOT": "_b",
            "VENDOR_TEST_BAD_ACTIONS": shell_path(self.work / "bad-actions"),
        })
        self.real_dd = subprocess.check_output([BASH, "-c", "command -v dd"], text=True).strip()
        self.mock("id", 'echo "$VENDOR_TEST_UID"')
        self.mock("getprop", 'case "$1" in ro.boot.slot_suffix) printf "%s\\n" "$VENDOR_TEST_SLOT" ;; esac')
        self.mock("blockdev", '''
if [ -n "$VENDOR_TEST_SIZE" ]; then echo "$VENDOR_TEST_SIZE"; exit; fi
[ "$1" = --getsize64 ] || exit 2
wc -c < "$2" | tr -d '[:space:]'
''')
        self.mock("df", 'printf "Filesystem 1024-blocks Used Available Capacity Mounted on\\nfixture 999999 0 %s 0%% /fixture\\n" "${VENDOR_TEST_FREE_KB:-999999}"')
        self.mock("dd", f'''
destination=""
for arg in "$@"; do
    case "$arg" in
        of=*) destination=${{arg#of=}} ;;
    esac
done
if [ -n "$destination" ]; then
    case "$destination" in "$VENDOR_TEST_OUT"/*) ;; *) echo bad-dd >> "$VENDOR_TEST_BAD_ACTIONS"; exit 99 ;; esac
    if [ "$VENDOR_TEST_READ_FAIL" = 1 ]; then printf partial > "$destination"; exit 1; fi
fi
exec "{self.real_dd}" "$@"
''')
        for name in ("insmod", "rmmod", "mount", "umount", "fastboot", "flash_image"):
            self.mock(name, f'echo {name} >> "$VENDOR_TEST_BAD_ACTIONS"; exit 99')
        source = (ROOT / "scripts/collect-hooks-defend.sh").read_text(encoding="utf-8")
        # Keep fixture commands ahead of Linux /sbin/blockdev and Android tools.
        source = re.sub(r'^PATH=.*$', 'PATH="$VENDOR_TEST_BIN:$PATH"', source, flags=re.M)
        source = re.sub(r'^MODULE_DIRS=.*$', f'MODULE_DIRS="{shell_path(self.modules)}"', source, flags=re.M)
        source = re.sub(r'^BLOCK_DIRS=.*$', f'BLOCK_DIRS="{shell_path(self.blocks)}"', source, flags=re.M)
        self.script = self.work / "collect.sh"
        self.script.write_text(source, encoding="utf-8", newline="\n")

    def mock(self, name, body):
        path = self.bin / name
        path.write_text("#!/bin/sh\n" + body + "\n", encoding="utf-8", newline="\n")
        path.chmod(0o755)

    def partition(self, slot="_b", magic=b"VNDRBOOT"):
        path = self.blocks / ("vendor_boot" + slot)
        payload = magic + slot.encode("ascii") + b"fixture" * 1200
        path.write_bytes(payload)
        return path, payload

    def collect(self, *args, ok=True):
        result = subprocess.run(
            [BASH, "-c", 'PATH="$VENDOR_TEST_BIN:$PATH"; export PATH; . "$0"', shell_path(self.script), "--output-dir", shell_path(self.out), *args],
            env=self.env, capture_output=True, text=True, encoding="utf-8", timeout=60,
        )
        self.assertFalse((self.work / "bad-actions").exists(), result.stdout + result.stderr)
        if ok:
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            archives = list(self.out.glob("*.tar.gz"))
            self.assertEqual(len(archives), 1, result.stdout + result.stderr)
            self.archive = tarfile.open(archives[0])
            self.addCleanup(self.archive.close)
            self.prefix = self.archive.getnames()[0].rstrip("/") + "/"
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse(list(self.out.glob("*.tar*")))
        return result

    def archived(self, name):
        return self.archive.extractfile(self.prefix + name).read()

    def test_reads_only_active_slot_and_preserves_both_sources(self):
        a, before_a = self.partition("_a")
        b, before_b = self.partition("_b")
        self.collect()
        self.assertEqual(self.archived("vendor_boot.img"), before_b)
        self.assertIn(b"slot=_b", self.archived("source.txt"))
        self.assertIn(b"No partitions were written", self.archived("README.txt"))
        self.assertEqual(a.read_bytes(), before_a)
        self.assertEqual(b.read_bytes(), before_b)

    def test_readable_ko_avoids_partition_export(self):
        ko = self.modules / "hooks_defend.ko"
        payload = b"\x7fELFfixture-vendor-ko"
        ko.write_bytes(payload)
        self.collect()
        self.assertEqual(self.archived("hooks_defend.ko"), payload)
        self.assertNotIn(self.prefix + "vendor_boot.img", self.archive.getnames())
        self.assertEqual(ko.read_bytes(), payload)

    def test_unknown_slot_on_slotted_device_is_not_guessed(self):
        self.partition("_a")
        self.partition("_b")
        self.env["VENDOR_TEST_SLOT"] = ""
        result = self.collect(ok=False)
        self.assertIn("refusing to guess", result.stderr)

    def test_missing_active_slot_does_not_fall_back_to_other_slot(self):
        self.partition("_a")
        result = self.collect(ok=False)
        self.assertIn("current-slot vendor_boot", result.stderr)

    def test_bad_magic_is_rejected_before_image_copy(self):
        self.partition(magic=b"NOTBOOT!")
        self.collect(ok=False)
        self.assertFalse(list(self.out.glob("*/vendor_boot.img")))

    def test_oversized_partition_is_rejected_before_image_copy(self):
        self.partition()
        self.env["VENDOR_TEST_SIZE"] = "268435457"
        self.collect(ok=False)
        self.assertFalse(list(self.out.glob("*/vendor_boot.img")))

    def test_insufficient_space_is_rejected_before_image_copy(self):
        self.partition()
        self.env["VENDOR_TEST_FREE_KB"] = "1"
        result = self.collect(ok=False)
        self.assertIn("Insufficient free space", result.stderr)
        self.assertFalse(list(self.out.glob("*/vendor_boot.img")))

    def test_failed_read_is_not_reported_as_complete(self):
        self.partition()
        self.env["VENDOR_TEST_READ_FAIL"] = "1"
        result = self.collect(ok=False)
        self.assertIn("Image read failed", result.stderr)
        self.assertNotIn("DONE", result.stdout)

    def test_size_mismatch_is_not_archived(self):
        _, payload = self.partition()
        self.env["VENDOR_TEST_SIZE"] = str(len(payload) + 512)
        result = self.collect(ok=False)
        self.assertIn("Copied size differs", result.stderr)

    def test_nonroot_creates_no_output(self):
        self.env["VENDOR_TEST_UID"] = "2000"
        result = self.collect(ok=False)
        self.assertIn("root shell", result.stderr)
        self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
