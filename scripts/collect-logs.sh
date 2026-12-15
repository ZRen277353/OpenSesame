#!/system/bin/sh
# OpenSesame diagnostics. Run after reproducing the failed module load:
#   su -c 'sh /sdcard/Download/collect-logs.sh'
# Reads kernel/module state; only writes the diagnostic directory/archive.
# Does not load/unload modules, mount debugfs, change parameters or clear logs.

PATH="/system/bin:/system/xbin:/vendor/bin:/sbin:$PATH"
export PATH
umask 077
DIAG_VERSION=2
BOOT_LOG_DIR="/data/adb/ksu/log"
OUT_BASE=""
COPY_MODULES=1
EXTRA_MODULE=""
TIME_LIMIT=8
LOG_LIMIT=4194304
FILE_LIMIT=16777216
COPY_BUDGET=33554432
COPIED_BYTES=0
MODULE_COUNT=0

usage() {
	printf '%s\n' \
		'Usage: sh collect-logs.sh [--output-dir DIR] [--module-file FILE] [--boot-log-dir DIR] [--no-module-copy]' \
		'  Default output: /sdcard/Download, falling back to /data/local/tmp.' \
		'  --module-file FILE   Include metadata and an optional copy of one extra ko.' \
		'  --boot-log-dir DIR   Read saved boot logs from DIR (default /data/adb/ksu/log).' \
		'  --no-module-copy     Collect logs/metadata without copying module binaries.'
}

while [ "$#" -gt 0 ]; do
	case "$1" in
		--output-dir|--module-file|--boot-log-dir)
			[ "$#" -ge 2 ] && [ -n "$2" ] || { usage; exit 2; }
			case "$1" in
				--output-dir) OUT_BASE="$2" ;;
				--module-file) EXTRA_MODULE="$2" ;;
				--boot-log-dir) BOOT_LOG_DIR="$2" ;;
			esac
			shift 2
			;;
		--no-module-copy) COPY_MODULES=0; shift ;;
		-h|--help) usage; exit 0 ;;
		*) printf 'Unknown argument: %s\n' "$1" >&2; usage; exit 2 ;;
	esac
done

BB=""
for candidate in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
	if [ -x "$candidate" ]; then BB="$candidate"; break; fi
done
if [ -z "$BB" ] && command -v busybox >/dev/null 2>&1; then
	BB=$(command -v busybox)
fi

tool() {
	if command -v "$1" >/dev/null 2>&1; then
		"$@"
	elif [ -n "$BB" ]; then
		"$BB" "$@"
	else
		printf 'Command unavailable: %s\n' "$1" >&2
		return 127
	fi
}

TIMEOUT_MODE=none
TIMEOUT_BIN=""
if command -v timeout >/dev/null 2>&1; then
	TIMEOUT_MODE=command
	TIMEOUT_BIN=$(command -v timeout)
elif [ -n "$BB" ] && "$BB" --list 2>/dev/null | "$BB" grep -qx timeout; then
	TIMEOUT_MODE=busybox
fi

with_timeout() {
	case "$TIMEOUT_MODE" in
		command) "$TIMEOUT_BIN" -s KILL "$TIME_LIMIT" "$@" ;;
		busybox) "$BB" timeout -s KILL "$TIME_LIMIT" "$@" ;;
		*) "$@" ;;
	esac
}

bounded() {
	if command -v "$1" >/dev/null 2>&1; then
		with_timeout "$@"
	elif [ -n "$BB" ]; then
		with_timeout "$BB" "$@"
	else
		printf 'Command unavailable: %s\n' "$1" >&2
		return 127
	fi
}

uid=$(tool id -u 2>/dev/null)
if [ "$uid" != 0 ]; then
	printf '%s\n' 'Please run this script in a root shell:' \
		"  su -c 'sh /sdcard/Download/collect-logs.sh'" >&2
	exit 1
fi

if [ -z "$OUT_BASE" ]; then
	for candidate in /sdcard/Download /storage/emulated/0/Download /data/local/tmp; do
		[ -d "${candidate%/*}" ] || continue
		if tool mkdir -p "$candidate" 2>/dev/null && [ -w "$candidate" ]; then
			OUT_BASE="$candidate"
			break
		fi
	done
fi
[ -n "$OUT_BASE" ] || { printf 'No output directory; use --output-dir DIR.\n' >&2; exit 1; }
case "$OUT_BASE" in /*) ;; *) OUT_BASE="$PWD/$OUT_BASE" ;; esac
tool mkdir -p "$OUT_BASE" || exit 1
stamp=$(tool date '+%Y%m%d-%H%M%S' 2>/dev/null)
[ -n "$stamp" ] || stamp=unknown-time
REPORT_NAME="OpenSesame-diag-$stamp-$$"
REPORT_DIR="$OUT_BASE/$REPORT_NAME"
tool mkdir "$REPORT_DIR" || exit 1
tool mkdir "$REPORT_DIR/modules" || exit 1
printf 'file\texit_status\n' > "$REPORT_DIR/command-status.tsv"
printf 'source\tbytes\tcopied_file\n' > "$REPORT_DIR/module-files.tsv"
: > "$REPORT_DIR/errors.txt"
: > "$REPORT_DIR/seen-module-paths.txt"

trim_file() {
	local file="$1" limit="$2" size half
	size=$(tool wc -c < "$file" 2>/dev/null | tool tr -d '[:space:]')
	case "$size" in ''|*[!0-9]*) return ;; esac
	[ "$size" -gt "$limit" ] || return 0
	half=$((limit / 2))
	{
		tool head -c "$half" "$file"
		printf '\n[TRUNCATED: keeping first and last %s bytes of %s bytes]\n' "$half" "$size"
		tool tail -c "$half" "$file"
	} > "$file.trimmed" && tool mv "$file.trimmed" "$file"
}

capture() {
	local name="$1" limit="$2" result
	shift 2
	bounded "$@" > "$REPORT_DIR/$name" 2>&1
	result=$?
	printf '%s\t%s\n' "$name" "$result" >> "$REPORT_DIR/command-status.tsv"
	trim_file "$REPORT_DIR/$name" "$limit"
	return 0
}

read_file() {
	local source="$1" destination="$2" limit="${3:-1048576}"
	if [ -r "$source" ]; then
		capture "$destination" "$limit" cat "$source"
	else
		printf '[Unavailable or unreadable] %s\n' "$source" > "$REPORT_DIR/$destination"
		printf '%s\tunavailable\n' "$destination" >> "$REPORT_DIR/command-status.tsv"
	fi
}

module_state() {
	local module="$1" file name
	{
		printf 'module=%s\n' "$module"
		if [ ! -d "/sys/module/$module" ]; then
			printf '[No /sys/module/%s]\n' "$module"
			return
		fi
		for name in initstate coresize initsize refcnt taint version srcversion; do
			file="/sys/module/$module/$name"
			[ -r "$file" ] || continue
			printf '\n[%s]\n' "$file"
			bounded cat "$file" 2>&1
		done
		for file in "/sys/module/$module"/parameters/* "/sys/module/$module"/sections/.* "/sys/module/$module"/sections/*; do
			[ -f "$file" ] || continue
			printf '\n[%s]\n' "$file"
			bounded cat "$file" 2>&1
		done
		printf '\n[holders]\n'
		bounded ls -l "/sys/module/$module/holders" 2>&1
	} > "$REPORT_DIR/module-$module.txt"
	trim_file "$REPORT_DIR/module-$module.txt" 1048576
}

include_module() {
	local source="$1" canonical base size prefix copied
	[ -f "$source" ] || { printf 'Module file unavailable: %s\n' "$source" >> "$REPORT_DIR/errors.txt"; return; }
	case "$source" in /*) ;; *) source="$PWD/$source" ;; esac
	canonical=$(bounded readlink -f "$source" 2>/dev/null)
	[ -n "$canonical" ] || canonical="$source"
	tool grep -Fxq "$canonical" "$REPORT_DIR/seen-module-paths.txt" && return 0
	printf '%s\n' "$canonical" >> "$REPORT_DIR/seen-module-paths.txt"
	MODULE_COUNT=$((MODULE_COUNT + 1))
	if [ "$MODULE_COUNT" -gt 16 ]; then
		printf 'More than 16 candidate modules; skipped: %s\n' "$source" >> "$REPORT_DIR/errors.txt"
		return
	fi
	base=${source##*/}
	base=$(printf '%s' "$base" | tool tr -c 'A-Za-z0-9._-' '_')
	prefix="modules/$MODULE_COUNT-$base"
	size=$(tool wc -c < "$source" 2>/dev/null | tool tr -d '[:space:]')
	case "$size" in ''|*[!0-9]*) size=0 ;; esac
	# Bound work on unexpectedly large files, including hashes and strings.
	if [ "$size" -le 0 ] || [ "$size" -gt "$FILE_LIMIT" ]; then
		printf '%s\t%s\tskipped-size-limit\n' "$source" "$size" >> "$REPORT_DIR/module-files.tsv"
		return
	fi
	capture "$prefix.sha256.txt" 4096 sha256sum "$source"
	capture "$prefix.modinfo.txt" 65536 modinfo "$source"
	capture "$prefix.strings.txt" 524288 strings "$source"
	copied=not-requested
	if [ "$COPY_MODULES" = 1 ] && [ $((COPIED_BYTES + size)) -le "$COPY_BUDGET" ]; then
		if bounded cp "$source" "$REPORT_DIR/$prefix" 2>> "$REPORT_DIR/errors.txt"; then
			copied="$prefix"
			COPIED_BYTES=$((COPIED_BYTES + size))
		else
			copied=copy-failed
		fi
	elif [ "$COPY_MODULES" = 1 ]; then
		copied=copy-budget-exceeded
	fi
	printf '%s\t%s\t%s\n' "$source" "$size" "$copied" >> "$REPORT_DIR/module-files.tsv"
}

printf '[1/5] Collecting kernel, build and runtime module state...\n'
{
	printf 'diagnostic_script_version=%s\n' "$DIAG_VERSION"
	printf 'date='; tool date '+%Y-%m-%d %H:%M:%S %z'
	printf 'timeout_provider=%s\n' "$TIMEOUT_MODE"
	printf 'busybox=%s\n' "${BB:-not-found}"
	printf 'copy_module_binaries=%s\n' "$COPY_MODULES"
	printf 'script='; bounded sha256sum "$0" 2>&1
	for property in ro.product.manufacturer ro.product.model ro.product.device ro.build.display.id ro.build.fingerprint ro.build.version.release ro.build.version.sdk ro.build.version.security_patch ro.vivo.os.version ro.vivo.product.version sys.boot_completed; do
		printf '%s=' "$property"
		bounded getprop "$property" 2>&1
	done
} > "$REPORT_DIR/device.txt"
capture uname.txt 65536 uname -a
capture identity.txt 4096 id
read_file /proc/version proc-version.txt
read_file /proc/uptime uptime.txt
read_file /proc/modules proc-modules.txt
read_file /proc/sys/kernel/modules_disabled modules-disabled.txt
read_file /proc/sys/kernel/kptr_restrict kptr-restrict.txt
read_file /proc/sys/kernel/dmesg_restrict dmesg-restrict.txt
capture debug-trace-mounts.txt 65536 grep -E ' (debugfs|tracefs) |/sys/kernel/(debug|tracing)' /proc/mounts
module_state opensesame
module_state hooks_defend
capture module-order.txt 4096 awk '
$1 == "opensesame" { open_line = NR }
$1 == "hooks_defend" { defend_line = NR }
END {
    printf "opensesame_line=%d\nhooks_defend_line=%d\n", open_line, defend_line
    print "Upstream Linux adds new modules at the head of this list."
    print "A smaller line number normally means a later insertion."
    print "Unloads/reloads and vendor changes can affect interpretation."
}' "$REPORT_DIR/proc-modules.txt"
read_file /sys/module/kernel/parameters/module_blacklist module-blacklist.txt
for name in module.prop config.conf opensesame.log runtime-state.txt runtime-kernel.log failcount attempt stable; do
	read_file "/data/adb/modules/opensesame/$name" "installed-$name.txt"
done

printf '[2/5] Collecting kernel logs and saved boot logs...\n'
capture boot-log-files.txt 65536 ls -ln "$BOOT_LOG_DIR"
for name in dmesg dmesg.old; do
	read_file "$BOOT_LOG_DIR/$name.log" "ksu-boot-$name.txt" "$LOG_LIMIT"
	capture "ksu-boot-$name-related.txt" 1048576 grep -iE 'opensesame|hooks.?defend|kprobe|kretprobe|ftrace|insmod|finit_module|init_module|load_module|module verification|module signature|version magic|unknown symbol|disagrees about version|module.*(denied|reject|fail)' "$REPORT_DIR/ksu-boot-$name.txt"
done
# Keep only relevant logcat lines, rather than copying all saved application logs.
for name in logcat logcat.old; do
	if [ -r "$BOOT_LOG_DIR/$name.log" ]; then
		capture "ksu-boot-$name-related.txt" 1048576 grep -iE 'opensesame|hooks.?defend|insmod|finit_module|init_module|version magic|unknown symbol|module verification' "$BOOT_LOG_DIR/$name.log"
	else
		printf '[Unavailable or unreadable] %s\n' "$BOOT_LOG_DIR/$name.log" > "$REPORT_DIR/ksu-boot-$name-related.txt"
	fi
done
capture dmesg.txt "$LOG_LIMIT" dmesg
capture dmesg-related.txt 1048576 grep -iE 'opensesame|hooks.?defend|kprobe|kretprobe|ftrace|insmod|finit_module|init_module|load_module|module verification|module signature|version magic|unknown symbol|disagrees about version|avc:.*denied|lockdown|cfi failure' "$REPORT_DIR/dmesg.txt"
capture logcat-related.txt 1048576 logcat -b all -d -v threadtime -t 3000 -e '[Oo]pen[Ss]esame|hooks_defend|insmod|finit_module|init_module|version magic|Unknown symbol|module verification'
# Vendor module symbol tables can take more than eight seconds to read.
TIME_LIMIT=30 capture kallsyms-related.txt 1048576 grep -E '\[(hooks_defend|opensesame)\]$| (same_magic|check_version|check_modinfo|load_module|do_init_module|may_init_module|module_sig_check|register_kprobe|register_kretprobe|register_kprobes|register_kretprobes|enable_kprobe|disable_kprobe|register_ftrace_function|ftrace_set_filter_ip|security_kernel_read_file|security_kernel_post_read_file|security_kernel_load_data|security_kernel_post_load_data|security_locked_down|__arm64_sys_finit_module|__arm64_sys_init_module|__do_sys_finit_module|__do_sys_init_module)(\.[^ ]*)?($| )' /proc/kallsyms
if [ -r /proc/config.gz ]; then
	capture kernel-config.txt 1048576 zcat /proc/config.gz
else
	printf '[Unavailable or unreadable] /proc/config.gz\n' > "$REPORT_DIR/kernel-config.txt"
fi
for file in /sys/fs/pstore/console-ramoops* /sys/fs/pstore/dmesg-ramoops* /proc/last_kmsg; do
	[ -f "$file" ] && [ -r "$file" ] || continue
	read_file "$file" "previous-boot-${file##*/}.txt" 2097152
done

printf '[3/5] Reading existing kprobe/ftrace diagnostics (no mounts or changes)...\n'
read_file /sys/kernel/debug/kprobes/list kprobes-list.txt
read_file /sys/kernel/debug/kprobes/enabled kprobes-enabled.txt
read_file /sys/kernel/debug/kprobes/blacklist kprobes-blacklist.txt
for trace_dir in /sys/kernel/tracing /sys/kernel/debug/tracing; do
	if [ "$trace_dir" = /sys/kernel/tracing ]; then label=tracefs; else label=debugfs-tracing; fi
	for name in current_tracer tracing_on enabled_functions kprobe_events kprobe_profile set_ftrace_filter set_ftrace_notrace; do
		read_file "$trace_dir/$name" "$label-$name.txt"
	done
done

printf '[4/5] Locating vendor hooks_defend and OpenSesame module files...\n'
: > "$REPORT_DIR/module-candidates.txt"
for module_dir in /vendor_dlkm/lib/modules /vendor/lib/modules /odm_dlkm/lib/modules /odm/lib/modules /system_dlkm/lib/modules /system/lib/modules /vendor_boot/lib/modules /first_stage_ramdisk/lib/modules /lib/modules /data/adb/modules/opensesame /data/adb/kmods /data/adb/ksu/kmods; do
	[ -d "$module_dir" ] || continue
	bounded find "$module_dir/" '(' -type f -o -type l ')' '(' -name '*hooks*defend*.ko*' -o -name '*opensesame*.ko*' ')' >> "$REPORT_DIR/module-candidates.txt" 2>> "$REPORT_DIR/errors.txt"
	for file in "$module_dir"/modules.load* "$module_dir"/modules.dep*; do
		[ -f "$file" ] || continue
		{
			printf '\n[%s]\n' "$file"
			bounded grep -inE 'hooks.?defend|opensesame' "$file" 2>&1
		} >> "$REPORT_DIR/vendor-load-config.txt"
	done
done
# Some firmware keeps modules outside lib/modules; include matching symlinks too.
for module_dir in /vendor /odm /system /system_ext /product /vendor_dlkm /odm_dlkm /system_dlkm /vendor_boot /first_stage_ramdisk /debug_ramdisk /mnt/vendor; do
	[ -d "$module_dir" ] || continue
	bounded find "$module_dir/" '(' -type f -o -type l ')' -name '*hooks*defend*.ko*' >> "$REPORT_DIR/module-candidates.txt" 2>> "$REPORT_DIR/errors.txt"
done
[ -z "$EXTRA_MODULE" ] || printf '%s\n' "$EXTRA_MODULE" >> "$REPORT_DIR/module-candidates.txt"
while IFS= read -r file; do
	[ -z "$file" ] || include_module "$file"
done < "$REPORT_DIR/module-candidates.txt"

{
	printf 'OpenSesame diagnostic bundle v%s\n\n' "$DIAG_VERSION"
	printf 'This is a snapshot AFTER reproducing the problem, not a load attempt.\n'
	printf 'No modules were loaded/unloaded, no parameters were changed, and no logs were cleared.\n'
	printf 'Missing/unreadable debugfs or tracefs files are recorded; no mounts were attempted.\n'
	printf 'Uses an allowlist of build properties; no full getprop or application data dump.\n\n'
	printf 'Key files: module-opensesame.txt, module-hooks_defend.txt, dmesg-related.txt,\n'
	printf 'dmesg.txt, ksu-boot-dmesg.txt, ksu-boot-dmesg.old.txt, module-order.txt,\n'
	printf 'kprobes-list.txt, kallsyms-related.txt and module-files.tsv.\n'
	printf 'command-status.tsv records command failures/timeouts, including unavailable tools.\n'
	printf 'Module binary copying: %s; bytes copied: %s (budget %s).\n\n' "$COPY_MODULES" "$COPIED_BYTES" "$COPY_BUDGET"
	if [ ! -d /sys/module/opensesame ]; then
		printf 'Observation: /sys/module/opensesame was not present at collection time.\n'
	else
		if [ -d /sys/module/hooks_defend ] && [ "$(bounded cat /sys/module/opensesame/parameters/hooks_defend_seen 2>/dev/null)" = 0 ]; then
			printf 'Observation: hooks_defend is live, but this observer has seen no module event.\n'
			printf 'The observer may have started after hooks_defend, including after an OpenSesame reload.\n'
			printf 'Check module-order.txt and saved boot logs; a snapshot cannot prove the first boot load order.\n\n'
		fi
		for name in vermagic crc hooks_defend hooks_defend_seen hooks_defend_blocked hooks_defend_missed hooks_defend_watching hooks_defend_preexisting hooks_defend_covered hooks_defend_raced hooks_defend_error hooks_defend_watch_ms hooks_defend_coming_ms hooks_defend_live_ms hooks_defend_going_ms hooks_defend_session_blocked; do
			printf '%s=' "$name"
			bounded cat "/sys/module/opensesame/parameters/$name" 2>&1
			printf '\n'
		done
	fi
	printf '\nSend the resulting .tar.gz (or .tar), not only the screenshot of this script.\n'
} > "$REPORT_DIR/README.txt"

printf '[5/5] Packing diagnostic files...\n'
ARCHIVE="$REPORT_DIR.tar.gz"
if tool tar -czf "$ARCHIVE" -C "$OUT_BASE" "$REPORT_NAME" 2>> "$REPORT_DIR/errors.txt"; then
	printf '\nDONE. Send this file:\n%s\n' "$ARCHIVE"
elif tool tar -cf "$REPORT_DIR.tar" -C "$OUT_BASE" "$REPORT_NAME" 2>> "$REPORT_DIR/errors.txt"; then
	printf '\nDONE (uncompressed). Send this file:\n%s\n' "$REPORT_DIR.tar"
else
	printf '\nArchive creation failed. Compress and send this directory:\n%s\n' "$REPORT_DIR" >&2
	exit 1
fi
printf '\nText summary: %s/README.txt\n' "$REPORT_DIR"
