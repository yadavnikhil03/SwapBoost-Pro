"""Runs bin/swapboost.sh in BusyBox against a fake phone: a folder with /proc, /sys and /data."""
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import time
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CTL = ROOT / "bin" / "swapboost.sh"
BUSYBOX = os.environ.get("BUSYBOX") or shutil.which("busybox")
GB = 1024 * 1024

# swapon/swapoff/mkswap/getprop as the kernel and Android would behave
TOOLS = {
    "getprop": 'sed -n "s/^$1=//p" "$SWAPBOOST_TEST_ROOT/props"',
    "mkswap": 'echo "mkswap $*" >> "$SWAPBOOST_TEST_ROOT/calls"',
    "swapoff": """echo "swapoff $*" >> "$SWAPBOOST_TEST_ROOT/calls"
s="$SWAPBOOST_TEST_ROOT/proc/swaps"; n="${1##*/}"
[ -e "$SWAPBOOST_TEST_ROOT/no_swapoff" ] && exit 1
grep -v "/$n " "$s" > "$s.new"; cat "$s.new" > "$s"; rm "$s.new" """,
    "swapon": """echo "swapon $*" >> "$SWAPBOOST_TEST_ROOT/calls"
prio=-2; [ "$1" = -p ] && { prio="$2"; shift 2; }
[ "$prio" -lt -2 ] && exit 1
n="${1##*/}"
case "$n" in
  zram*) mb=$(($(cat "$SWAPBOOST_TEST_ROOT/sys/block/$n/disksize") / 1048576))
         [ -e "$SWAPBOOST_TEST_ROOT/max_mb" ] && [ "$mb" -gt "$(cat "$SWAPBOOST_TEST_ROOT/max_mb")" ] && exit 1 ;;
  *) [ -e "$SWAPBOOST_TEST_ROOT/no_swapfile" ] && exit 1
     mb=$(($(stat -c %s "$1") / 1048576)) ;;
esac
# Like a kernel with 4K pages and a mkswap that believes in 16K
[ -e "$SWAPBOOST_TEST_ROOT/bad_mkswap" ] && ! grep -q SWAPSPACE2 "$1" && mb=$((mb / 4))
echo "$1 file $((mb * 1024)) 0 $prio" >> "$SWAPBOOST_TEST_ROOT/proc/swaps" """,
    "df": 'echo "Filesystem 1M-blocks Used Available Use% Mounted"; echo "/dev/x 100000 1 $(cat "$SWAPBOOST_TEST_ROOT/free_mb") 1% /data"',
}


@unittest.skipUnless(BUSYBOX, "needs busybox")
class ControllerTest(unittest.TestCase):
    def setUp(self):
        self.root = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.root, True)
        # Functions, because BusyBox can prefer its own applets over programs in PATH
        self.put("tools.sh", "".join(f"{name}() (\n{body}\n)\n" for name, body in TOOLS.items()))
        self.put("proc/meminfo", f"MemTotal: {8 * GB} kB\nMemAvailable: {4 * GB} kB\n")
        self.put("proc/swaps", "Filename Type Size Used Priority\n/dev/block/zram0 partition 3145728 0 -2\n")
        self.put("proc/sys/kernel/random/boot_id", "boot-1\n")
        self.put("proc/sys/vm/swappiness", "60\n")
        self.put("proc/sys/vm/vfs_cache_pressure", "100\n")
        self.put("proc/sys/vm/page-cluster", "3\n")
        self.put("sys/block/zram0/disksize", str(3 * 1024**3))
        self.put("sys/block/zram0/comp_algorithm", "lzo [lz4] zstd\n")
        self.put("sys/block/zram0/mm_stat", "0 0 0 0 0 0 0 0\n")
        self.put("sys/block/zram0/reset", "")
        self.put("dev/block/zram0", "")
        self.put("props", "sys.boot_completed=1\nro.build.version.sdk=36\nro.product.model=Bob\"s \\ Phone\n")
        self.put("free_mb", "50000")
        (self.root / "data").mkdir()

    def put(self, path, text):
        target = self.root / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
        return target

    def text(self, path):
        return (self.root / path).read_text()

    def ctl(self, *args, check=True):
        env = dict(os.environ, SWAPBOOST_BB=BUSYBOX, SWAPBOOST_TEST_ROOT=str(self.root),
                   SWAPBOOST_SETTLE="0", SWAPBOOST_WATCH="0")
        done = subprocess.run([BUSYBOX, "sh", str(CTL), *args], env=env, capture_output=True, text=True, timeout=60)
        if check:
            self.assertEqual(done.returncode, 0, done.stderr)
        return done

    def status(self):
        return json.loads(self.ctl("status").stdout)

    def run_job(self, *args):
        self.ctl(*args)
        for _ in range(100):
            state = self.status()
            if not state["job"]["busy"]:
                return state
            time.sleep(0.1)
        self.fail("job never finished")

    def test_status_is_json_even_with_odd_names(self):
        self.assertEqual(self.status()["system"]["model"], 'Bob"s \\ Phone')

    def test_balanced_resizes_and_keeps_rom_algorithm(self):
        state = self.run_job("preset", "balanced")
        self.assertEqual(state["job"]["result"], "ok")
        self.assertEqual(state["zram"]["size_mb"], 4096)
        self.assertEqual(state["vm"]["swappiness"], 100)
        self.assertIn("swapon -p 100", self.text("calls"))

    def test_balanced_never_shrinks_the_rom_size(self):
        self.put("proc/swaps", "Filename Type Size Used Priority\n/dev/block/zram0 partition 6291456 0 -2\n")
        self.put("sys/block/zram0/disksize", str(6 * 1024**3))
        self.assertEqual(self.run_job("preset", "balanced")["zram"]["size_mb"], 6144)
        self.assertFalse((self.root / "calls").exists(), "an unchanged zRAM must not be reset")

    def test_partly_used_device_counts_as_its_swap_size(self):
        # Seen on Android 17 with 16K pages: a 6 GB device with a 1.5 GB swap area
        self.put("sys/block/zram0/disksize", str(6 * 1024**3))
        self.put("proc/swaps", "Filename Type Size Used Priority\n/dev/block/zram0 partition 1572848 0 -2\n")
        self.assertEqual(self.status()["zram"]["size_mb"], 1536)
        self.assertEqual(self.run_job("preset", "balanced")["zram"]["size_mb"], 4096)

    def test_wrongly_formatted_swap_is_redone(self):
        self.put("bad_mkswap", "")
        state = self.run_job("set", "SWAPFILE_MB=20")
        self.assertEqual((state["zram"]["size_mb"], state["job"]["result"]), (4096, "ok"))
        header = (self.root / "data/swapboost.swap").read_bytes()[1024:4096]
        self.assertEqual(header[:12], bytes([1, 0, 0, 0, 255, 19, 0, 0, 0, 0, 0, 0]))
        self.assertTrue(header.endswith(b"SWAPSPACE2"))

    def test_stock_brings_everything_back(self):
        self.run_job("set", "ZRAM_PCT=80", "SWAPFILE_MB=2")
        state = self.run_job("preset", "stock")
        self.assertEqual(state["zram"]["size_mb"], 3072)
        self.assertEqual(state["vm"], {"swappiness": 60, "cache_pressure": 100})
        self.assertEqual(self.text("proc/sys/vm/page-cluster").strip(), "3")
        self.assertFalse((self.root / "data/swapboost.swap").exists())

    def test_swapfile_ranks_below_zram(self):
        state = self.run_job("set", "SWAPFILE_MB=2")
        self.assertTrue(state["swapfile"]["active"])
        self.assertEqual(state["config"]["preset"], "balanced")
        self.assertTrue(self.text("calls").strip().endswith("swapon " + str(self.root / "data/swapboost.swap")))
        self.assertFalse(self.run_job("set", "SWAPFILE_MB=0")["swapfile"]["active"])

    def test_swapfile_needs_free_storage(self):
        self.put("free_mb", "2049")
        state = self.run_job("set", "SWAPFILE_MB=2")
        self.assertEqual(state["job"]["result"], "error")
        self.assertFalse((self.root / "data/swapboost.swap").exists())

    def test_rejected_swapfile_is_deleted(self):
        self.put("no_swapfile", "")
        self.assertEqual(self.run_job("set", "SWAPFILE_MB=2")["job"]["result"], "error")
        self.assertFalse((self.root / "data/swapboost.swap").exists())

    def test_full_memory_postpones_the_resize(self):
        self.put("proc/swaps", f"Filename Type Size Used Priority\n/dev/block/zram0 partition {3 * GB} {3 * GB} -2\n")
        self.put("proc/meminfo", f"MemTotal: {8 * GB} kB\nMemAvailable: {1 * GB} kB\n")
        state = self.run_job("preset", "balanced")
        self.assertEqual(state["job"]["result"], "note")
        self.assertEqual(state["zram"]["size_mb"], 3072)

    def test_refused_size_rolls_back(self):
        self.put("max_mb", "3500")
        state = self.run_job("preset", "balanced")
        self.assertEqual(state["job"]["result"], "error")
        self.assertTrue(state["zram"]["active"])
        self.assertEqual(state["zram"]["size_mb"], 3072)

    def test_failed_swapoff_changes_nothing(self):
        self.put("no_swapoff", "")
        state = self.run_job("preset", "balanced")
        self.assertEqual((state["job"]["result"], state["zram"]["size_mb"]), ("error", 3072))

    def test_rom_writeback_is_left_alone_until_asked(self):
        self.put("sys/block/zram0/backing_dev", "/dev/block/loop7\n")
        state = self.run_job("preset", "balanced")
        self.assertTrue(state["zram"]["managed"])
        self.assertEqual(state["zram"]["size_mb"], 3072)
        self.assertEqual(self.run_job("set", "TAKEOVER=1")["zram"]["size_mb"], 4096)

    def test_phone_without_zram(self):
        shutil.rmtree(self.root / "sys/block/zram0")
        self.put("proc/swaps", "Filename Type Size Used Priority\n")
        state = self.run_job("set", "SWAPFILE_MB=2")
        self.assertFalse(state["zram"]["supported"])
        self.assertTrue(state["swapfile"]["active"])

    def test_missing_algorithm_falls_back(self):
        self.put("sys/block/zram0/comp_algorithm", "lzo [lz4]\n")
        self.assertEqual(self.run_job("preset", "max")["zram"]["size_mb"], 6144)

    def test_bad_settings_are_rejected(self):
        for bad in ["ZRAM_PCT=0", "ZRAM_PCT=$(id)", "COMP=lz4;id", "SWAPPINESS=201", "SWAPFILE_MB=-1", "PATH=/x", "PRESET=../x", "junk"]:
            self.assertNotEqual(self.ctl("set", bad, check=False).returncode, 0, bad)

    def test_edited_config_cannot_run_code(self):
        self.put("data/adb/swapboost/config.prop", "PRESET=custom\nCOMP=$(touch pwned)\nZRAM_PCT=40`id`\nSWAPPINESS=70\n")
        config = self.status()["config"]
        self.assertEqual((config["comp"], config["zram_pct"], config["swappiness"]), ("auto", 50, 70))

    def test_boot_applies_and_clears_the_guard(self):
        self.ctl("boot")
        self.assertEqual(self.status()["zram"]["size_mb"], 4096)
        self.assertFalse((self.root / "data/adb/swapboost/boot_guard").exists())

    def test_boot_pauses_after_two_crashes(self):
        self.put("data/adb/swapboost/boot_guard", "2\n")
        self.ctl("boot")
        state = self.status()
        self.assertTrue(state["job"]["paused"])
        self.assertEqual(state["zram"]["size_mb"], 3072)
        self.assertFalse(self.run_job("apply")["job"]["paused"])

    def test_lock_from_before_a_reboot_is_ignored(self):
        self.put("data/adb/swapboost/lock/pid", str(os.getpid()))
        self.put("data/adb/swapboost/lock/boot", "boot-0\n")
        self.assertEqual(self.run_job("preset", "balanced")["zram"]["size_mb"], 4096)


if __name__ == "__main__":
    unittest.main()
