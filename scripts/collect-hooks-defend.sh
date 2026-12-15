#!/system/bin/sh
# Read-only evidence collector for hooks_defend in the first-stage ramdisk.
# Copies a readable ko, or exports the CURRENT slot's vendor_boot for offline
# extraction. Never flashes a partition, loads a module, or changes kernel state.
PATH="/system/bin:/system/xbin:/vendor/bin:/sbin:$PATH"
export PATH
umask 077

OUT_BASE=/sdcard/Download
EXTRA_MODULE=""
MAX_IMAGE_BYTES=268435456
MODULE_DIRS="/lib/modules /first_stage_ramdisk/lib/modules /vendor_boot/lib/modules /proc/1/root/lib/modules /vendor_dlkm/lib/modules /vendor/lib/modules /odm_dlkm/lib/modules /system_dlkm/lib/modules"
BLOCK_DIRS="/dev/block/by-name /dev/block/bootdevice/by-name"

usage() {
	printf '%s\n' 'Usage: sh collect-hooks-defend.sh [--output-dir DIR] [--module-file FILE]' \
		'Requires root. Reads a vendor ko or the active vendor_boot partition only.' \
		'Output may include a vendor_boot image of up to 256 MiB. No partition writes.'
}
fail() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
while [ "$#" -gt 0 ]; do
	case "$1" in
		--output-dir|--module-file)
			[ "$#" -ge 2 ] || { usage >&2; exit 2; }
			case "$1" in --output-dir) OUT_BASE="$2" ;; --module-file) EXTRA_MODULE="$2" ;; esac
			shift 2 ;;
		-h|--help) usage; exit 0 ;;
		*) usage >&2; exit 2 ;;
	esac
done

BB=""
for candidate in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox; do
	if [ -x "$candidate" ]; then BB="$candidate"; break; fi
done
if [ -z "$BB" ] && command -v busybox >/dev/null 2>&1; then BB=$(command -v busybox); fi
tool() {
	if command -v "$1" >/dev/null 2>&1; then "$@"
	elif [ -n "$BB" ]; then "$BB" "$@"
	else printf 'Command unavailable: %s\n' "$1" >&2; return 127
	fi
}
[ "$(tool id -u 2>/dev/null)" = 0 ] || fail 'Run in a root shell with su -c.'
case "$OUT_BASE" in /*) ;; *) fail '--output-dir must be an absolute directory.' ;; esac
tool mkdir -p "$OUT_BASE" || fail 'Cannot create output directory.'
REPORT_NAME="OpenSesame-vendor-$(tool date +%Y%m%d-%H%M%S)-$$"
REPORT_DIR="$OUT_BASE/$REPORT_NAME"
tool mkdir "$REPORT_DIR" || fail 'Cannot create a fresh report directory.'

{
	printf 'collector_version=1\n'
	tool date '+date=%Y-%m-%d %H:%M:%S %z'
	tool uname -a
	for property in ro.product.model ro.boot.slot_suffix ro.boot.slot; do
		printf '%s=' "$property"; getprop "$property"
	done
	for state in /proc/sys/kernel/random/boot_id /proc/uptime /sys/module/opensesame/version /sys/module/hooks_defend/version /sys/module/hooks_defend/srcversion /sys/module/opensesame/parameters/hooks_defend*; do
		[ -r "$state" ] || continue
		printf '\n[%s]\n' "$state"; tool cat "$state"; printf '\n'
	done
} > "$REPORT_DIR/runtime.txt" 2>&1
for name in modules_info modules_info.old; do
	file="/data/adb/ksu/log/$name"
	[ ! -r "$file" ] || tool head -c 65536 "$file" > "$REPORT_DIR/$name.txt" 2>/dev/null
done

SOURCE=""
if [ -n "$EXTRA_MODULE" ]; then
	[ -f "$EXTRA_MODULE" ] && [ -r "$EXTRA_MODULE" ] || fail 'Requested ko is not a readable file.'
	SOURCE="$EXTRA_MODULE"
else
	for directory in $MODULE_DIRS; do
		if [ -f "$directory/hooks_defend.ko" ] && [ -r "$directory/hooks_defend.ko" ]; then
			SOURCE="$directory/hooks_defend.ko"; break
		fi
	done
fi
if [ -n "$SOURCE" ]; then
	SIZE=$(tool wc -c < "$SOURCE" | tool tr -d '[:space:]')
	case "$SIZE" in ''|*[!0-9]*) fail 'Cannot determine ko size.' ;; esac
	[ "$SIZE" -gt 4 ] && [ "$SIZE" -le 16777216 ] || fail 'ko size is outside the 4-byte to 16-MiB limit.'
	MAGIC=$(tool od -An -tx1 -N4 "$SOURCE" | tool tr -d '[:space:]')
	[ "$MAGIC" = 7f454c46 ] || fail 'Requested ko is not an uncompressed ELF file.'
	printf 'source=%s\nbytes=%s\n' "$SOURCE" "$SIZE" > "$REPORT_DIR/source.txt"
	tool cp "$SOURCE" "$REPORT_DIR/hooks_defend.ko" || fail 'Cannot copy ko.'
	PAYLOAD=hooks_defend.ko
else
	SLOT=$(getprop ro.boot.slot_suffix 2>/dev/null)
	[ -n "$SLOT" ] || SLOT=$(getprop ro.boot.slot 2>/dev/null)
	case "$SLOT" in
		_a|a) SLOT=_a ;;
		_b|b) SLOT=_b ;;
		'') SLOT="" ;;
		*) fail 'Unrecognized boot slot; refusing to guess a partition.' ;;
	esac
	if [ -z "$SLOT" ]; then
		for directory in $BLOCK_DIRS; do
			if [ -e "$directory/vendor_boot_a" ] || [ -e "$directory/vendor_boot_b" ]; then
				fail 'Boot slot is unknown on a slotted device; refusing to guess a partition.'
			fi
		done
	fi
	for directory in $BLOCK_DIRS; do
		if [ -r "$directory/vendor_boot$SLOT" ]; then SOURCE="$directory/vendor_boot$SLOT"; break; fi
	done
	[ -n "$SOURCE" ] || fail 'No readable ko or current-slot vendor_boot found. Provide the stock vendor_boot image for this firmware.'
	RESOLVED=$(tool readlink -f "$SOURCE" 2>/dev/null)
	# With no slot information, a suffixed alias would amount to guessing.
	if [ -z "$SLOT" ]; then
		case "$RESOLVED" in *vendor_boot_a|*vendor_boot_b) fail 'Slot is unknown and vendor_boot points to a slotted image; refusing to guess.' ;; esac
	fi
	MAGIC=$(tool dd if="$SOURCE" bs=8 count=1 2>/dev/null)
	[ "$MAGIC" = VNDRBOOT ] || fail 'Selected partition does not start with the Android vendor_boot magic.'
	SIZE=$(tool blockdev --getsize64 "$SOURCE" 2>/dev/null)
	case "$SIZE" in
		''|*[!0-9]*)
			SECTORS=""
			NODE=${RESOLVED##*/}
			[ -z "$NODE" ] || SECTORS=$(tool cat "/sys/class/block/$NODE/size" 2>/dev/null)
			case "$SECTORS" in ''|*[!0-9]*) fail 'Cannot determine partition size; no image was copied.' ;; esac
			[ "$SECTORS" -le 524288 ] || fail 'Partition exceeds 256 MiB; no image was copied.'
			SIZE=$((SECTORS * 512)) ;;
	esac
	[ "$SIZE" -ge 4096 ] && [ "$SIZE" -le "$MAX_IMAGE_BYTES" ] || fail 'Partition size is outside the 4-KiB to 256-MiB limit.'
	FREE_KB=$(tool df -Pk "$OUT_BASE" | tool awk 'NR > 1 { available=$4 } END { print available }')
	case "$FREE_KB" in ''|*[!0-9]*) fail 'Cannot check free output space.' ;; esac
	REQUIRED_KB=$(((SIZE * 2 + 10485760 + 1023) / 1024))
	[ "$FREE_KB" -ge "$REQUIRED_KB" ] || fail 'Insufficient free space for the image and its archive.'
	printf 'source=%s\nresolved=%s\nslot=%s\nbytes=%s\n' "$SOURCE" "$RESOLVED" "$SLOT" "$SIZE" > "$REPORT_DIR/source.txt"
	printf 'Reading current-slot %s (%s bytes)...\n' "$SOURCE" "$SIZE"
	tool dd if="$SOURCE" of="$REPORT_DIR/vendor_boot.img" bs=1048576 count=$(((SIZE + 1048575) / 1048576)) 2> "$REPORT_DIR/copy.log" || fail 'Image read failed; incomplete evidence remains in the report directory.'
	PAYLOAD=vendor_boot.img
fi
COPIED=$(tool wc -c < "$REPORT_DIR/$PAYLOAD" | tool tr -d '[:space:]')
[ "$COPIED" = "$SIZE" ] || fail 'Copied size differs from source size; the report is incomplete.'
if ! tool sha256sum "$REPORT_DIR/$PAYLOAD" > "$REPORT_DIR/SHA256SUMS.txt"; then
	fail 'Cannot calculate the payload SHA-256.'
fi
printf '%s\n' \
	'OpenSesame hooks_defend evidence. No partitions were written or flashed.' \
	'No modules were loaded/unloaded, and no sysfs settings were changed.' \
	'The payload is either a readable hooks_defend.ko or the current-slot vendor_boot image.' \
	'vendor_boot is collected for OFFLINE ramdisk extraction; this script does not patch it.' \
	'See runtime.txt for the boot ID and observer session state, and source.txt for the source.' \
	'The report stays on this device. Send only the archive path printed below.' \
	> "$REPORT_DIR/README.txt"
if tool tar -czf "$REPORT_DIR.tar.gz" -C "$OUT_BASE" "$REPORT_NAME"; then
	printf '\nDONE. Send this file:\n%s\n' "$REPORT_DIR.tar.gz"
elif tool tar -cf "$REPORT_DIR.tar" -C "$OUT_BASE" "$REPORT_NAME"; then
	printf '\nDONE (uncompressed). Send this file:\n%s\n' "$REPORT_DIR.tar"
else
	fail "Could not create an archive. Evidence remains in $REPORT_DIR"
fi
