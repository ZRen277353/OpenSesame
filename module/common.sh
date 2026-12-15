#!/bin/sh
# OpenSesame 公共函数: 配置读写 / KMI 识别 / vermagic 学习回写 / 内核模块加载
# 由 action.sh / service.sh / control.sh source, 不单独执行。

MODDIR="${MODDIR:-${0%/*}}"
MODNAME=opensesame
KO=""; KOOFF=""; KMI=""
CONFIG_FILE="$MODDIR/config.conf"
LOG_FILE="$MODDIR/opensesame.log"

# KSU/SukiSU/Magisk 自带的 busybox
BB=""
for b in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox /data/adb/magisk/busybox busybox; do
	if [ -x "$b" ] || command -v "$b" >/dev/null 2>&1; then
		BB="$b"
		break
	fi
done

LOCK_DIR="/data/local/tmp/.opensesame.lock"
acquire_lock() {
	if ! mkdir "$LOCK_DIR" 2>/dev/null; then
		log "另一个加载流程正在执行, 本次跳过"
		return 1
	fi
	return 0
}
release_lock() { rmdir "$LOCK_DIR" 2>/dev/null; }

trim_log() {
	[ -f "$LOG_FILE" ] || return 0
	size=$(wc -c < "$LOG_FILE" 2>/dev/null || echo 0)
	[ "$size" -le 262144 ] && return 0
	tail -c 262144 "$LOG_FILE" > "$LOG_FILE.tmp.$$" 2>/dev/null || return 0
	mv "$LOG_FILE.tmp.$$" "$LOG_FILE" 2>/dev/null
}

log() {
	msg="[opensesame] $*"
	echo "$msg"
	[ -n "$MODDIR" ] || return 0
	ts=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "unknown-time")
	echo "$ts $msg" >> "$LOG_FILE" 2>/dev/null || true
	trim_log
}

config_default() {
	case "$1" in
		vermagic|crc|hooks_defend) echo 1 ;;
		*) echo 0 ;;
	esac
}

config_get() {
	key="$1"
	default="${2:-$(config_default "$key")}"
	value=$(sed -n "s/^${key}=//p" "$CONFIG_FILE" 2>/dev/null | tail -n 1)
	case "$value" in
		0|1) echo "$value" ;;
		*) echo "$default" ;;
	esac
}

config_set() {
	key="$1"
	value="$2"
	case "$key" in
		vermagic|crc|hooks_defend|auto_start) ;;
		*) log "未知配置: $key"; return 1 ;;
	esac
	case "$value" in
		0|1) ;;
		*) log "配置值无效: $key=$value"; return 1 ;;
	esac
	tmp="$CONFIG_FILE.tmp.$$"
	{
		for k in vermagic crc hooks_defend auto_start; do
			if [ "$k" = "$key" ]; then
				echo "$k=$value"
			else
				echo "$k=$(config_get "$k")"
			fi
		done
	} > "$tmp" || return 1
	mv "$tmp" "$CONFIG_FILE" 2>/dev/null || return 1
}

any_feature_enabled() {
	[ "$(config_get vermagic)" = "1" ] ||
		[ "$(config_get crc)" = "1" ] ||
		[ "$(config_get hooks_defend)" = "1" ]
}

feature_args() {
	# Always pass all switches: omitted ko parameters now default to enabled.
	printf 'vermagic=%s crc=%s hooks_defend=%s' \
		"$(config_get vermagic)" "$(config_get crc)" "$(config_get hooks_defend)"
}

feature_summary() {
	summary=""
	for feature in vermagic crc hooks_defend; do
		[ "$(config_get "$feature")" = "1" ] || continue
		[ -z "$summary" ] || summary="$summary + "
		summary="$summary$feature"
	done
	[ -n "$summary" ] || summary="无"
	printf '%s' "$summary"
}

module_value() {
	# Preserve unavailable values: missing diagnostics must not become a false zero.
	cat "/sys/module/$MODNAME/$1" 2>/dev/null | tr -d '\r\n'
}

target_loaded() {
	[ -d /sys/module/hooks_defend ]
}

defend_state() {
	local error watching covered raced seen session late_error late_ready late_targets
	loaded || { echo unloaded; return; }
	error=$(module_value parameters/hooks_defend_error)
	if [ "$(active_feature hooks_defend)" != 1 ]; then
		case "$error" in ''|0) echo disabled ;; *) echo error ;; esac
		return
	fi
	# A late result can be useful even if early observer setup failed.
	if [ "$(module_counter hooks_defend_late_disabled)" -gt 0 ]; then
		echo late_requests_disabled; return
	fi
	covered=$(module_value parameters/hooks_defend_covered)
	session=$(module_counter hooks_defend_session_blocked)
	if [ "$covered" = 1 ] && [ "$session" -gt 0 ]; then
		echo requests_disabled; return
	fi
	late_error=$(module_value parameters/hooks_defend_late_error)
	late_ready=$(module_value parameters/hooks_defend_late_ready)
	if [ "$late_ready" = 1 ]; then
		case "$late_error" in ''|0) echo late_no_matches ;; *) echo late_error ;; esac
		return
	fi
	late_targets=$(module_counter hooks_defend_late_targets)
	if [ "$late_targets" -gt 0 ] && [ "$late_error" = 0 ]; then
		if target_loaded; then echo late_pending; else echo waiting; fi
		return
	fi
	if target_loaded; then
		case "$late_error" in ''|0) ;; *) echo late_error; return ;; esac
	fi
	case "$error" in ''|0) ;; *) echo error; return ;; esac
	watching=$(module_value parameters/hooks_defend_watching)
	[ "$watching" != 0 ] || { echo unavailable; return; }
	raced=$(module_value parameters/hooks_defend_raced)
	[ "$raced" != 1 ] || { echo incomplete; return; }
	target_loaded || { echo waiting; return; }
	seen=$(module_value parameters/hooks_defend_seen)
	if [ "$covered" = 1 ]; then
		echo observed_no_requests
	elif [ "$covered" = 0 ] || [ "$seen" = 0 ]; then
		echo target_unobserved
	else
		echo legacy_unknown
	fi
}

observer_status_output() {
	local name value
	if target_loaded; then echo hooks_defend_target_loaded=1; else echo hooks_defend_target_loaded=0; fi
	echo "hooks_defend_state=$(defend_state)"
	value=$(module_value version)
	echo "running_version=${value:-unknown}"
	for name in hooks_defend_watching hooks_defend_preexisting hooks_defend_covered hooks_defend_raced hooks_defend_error hooks_defend_watch_ms hooks_defend_coming_ms hooks_defend_live_ms hooks_defend_going_ms hooks_defend_session_blocked hooks_defend_late_ready hooks_defend_late_error hooks_defend_late_disabled hooks_defend_late_candidates hooks_defend_late_symbols hooks_defend_late_targets hooks_defend_late_scan_ms hooks_defend_late_restore_errors; do
		value=$(module_value "parameters/$name")
		echo "$name=${value:-unknown}"
	done
}

record_runtime_status() {
	local tmp="$MODDIR/runtime-state.txt.tmp.$$"
	local kernel_tmp="$MODDIR/runtime-kernel.log.tmp.$$"
	(
		umask 077
		{
			printf 'captured_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
			printf 'boot_id=%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
			printf 'uptime=%s\n' "$(cat /proc/uptime 2>/dev/null)"
			if loaded; then echo loaded=1; else echo loaded=0; fi
			for name in vermagic crc hooks_defend hooks_defend_seen hooks_defend_blocked hooks_defend_missed; do
				printf '%s=%s\n' "$name" "$(module_value "parameters/$name")"
			done
			observer_status_output
		} > "$tmp" && mv "$tmp" "$MODDIR/runtime-state.txt"
	) || { log "无法保存运行状态快照"; return 1; }
	# Capture relevant boot messages before a noisy vendor log overwrites them.
	(
		umask 077
		dmesg 2>/dev/null | grep -iE 'opensesame|hooks.?defend|module verification|version magic|unknown symbol|disagrees about version' |
			tail -c 65536 > "$kernel_tmp"
		if [ -s "$kernel_tmp" ]; then
			{
				printf '# captured_at=%s\n' "$(date '+%Y-%m-%d %H:%M:%S %z')"
				printf '# boot_id=%s\n' "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)"
				cat "$kernel_tmp"
			} > "$kernel_tmp.header" && mv "$kernel_tmp.header" "$MODDIR/runtime-kernel.log"
		fi
		rm -f "$kernel_tmp"
	)
	case "$(defend_state)" in
		target_unobserved) log "hooks_defend 已加载，当前 ko 未覆盖其初始化；更新支持后置处理的 ko 并查看 late 状态" ;;
		late_no_matches) log "hooks_defend 后置扫描完成，未确认可停用的静态加载探针；请采集厂商 ko" ;;
		late_error) log "hooks_defend 后置处理失败，请查看 late_error 和内核日志" ;;
		incomplete) log "hooks_defend 初始化与监听安装发生竞态，本次覆盖不完整" ;;
		error|unavailable) log "hooks_defend 监听不可用，请查看运行状态快照" ;;
	esac
	return 0
}

module_counter() {
	name="$1"
	loaded || { echo 0; return 0; }
	value=$(module_value "parameters/$name")
	case "$value" in
		''|*[!0-9]*) echo 0 ;;
		*) echo "$value" ;;
	esac
}

active_feature() {
	name="$1"
	loaded || { echo 0; return 0; }
	v=$(module_value "parameters/$name")
	case "$v" in
		y|Y|1) echo 1 ;;
		*) echo 0 ;;
	esac
}

write_feature() {
	name="$1"
	value="$2"
	path="/sys/module/$MODNAME/parameters/$name"
	[ -e "$path" ] || { log "参数不存在: $name"; return 1; }
	echo "$value" > "$path" || { log "参数写入失败: $name=$value"; return 1; }
	return 0
}

# 按 uname -r 识别设备的 GKI KMI, 选择对应的 ko (SakiSU 式自动适配)
select_ko() {
	local kv
	kv=$(uname -r)
	case "$kv" in
		*android16*6.12*|*6.12*android16*) KMI=android16-6.12 ;;
		*android15*6.6*|*6.6*android15*)   KMI=android15-6.6 ;;
		*android14*5.15*|*5.15*android14*) KMI=android14-5.15 ;;
		*android13*5.15*|*5.15*android13*) KMI=android13-5.15 ;;
		*android13*5.10*|*5.10*android13*) KMI=android13-5.10 ;;
		*android12*5.10*|*5.10*android12*) KMI=android12-5.10 ;;
		*6.1*)                             KMI=android14-6.1 ;;
		*6.6*)                             KMI=android15-6.6 ;;
		*) return 1 ;;
	esac
	# 一体包布局: kos/opensesame-<KMI>.ko; 单 KMI 包布局: 根目录 opensesame.ko
	if [ -f "$MODDIR/kos/opensesame-$KMI.ko" ]; then
		KO="$MODDIR/kos/opensesame-$KMI.ko"
		KOOFF="$MODDIR/kos/opensesame-$KMI.offset"
	elif [ -f "$MODDIR/opensesame.ko" ]; then
		KO="$MODDIR/opensesame.ko"
		KOOFF="$MODDIR/opensesame.offset"
	else
		log "KMI 识别为 $KMI, 但模块目录里找不到 ko 文件, 请重新安装最新版模块包"
		return 1
	fi
	log "设备 KMI: $KMI (uname: $kv)"
	return 0
}

# 设备真实 vermagic 优先从厂商自带模块读取 (不产生失败日志)
vermagic_from_vendor() {
	local f v
	for f in /vendor_dlkm/lib/modules/*.ko /vendor/lib/modules/*.ko /odm/lib/modules/*.ko; do
		[ -f "$f" ] || continue
		v=$(sed -n "s/.*vermagic=\([ -~]\{1,\}\).*/\1/p" "$f" 2>/dev/null | head -n 1)
		if [ -n "$v" ]; then
			echo "$v"
			return 0
		fi
	done
	return 1
}

# 兜底: 试载失败后, 从内核日志解析 "version magic '..' should be '..'" (ksuinit 同款思路)
vermagic_from_kmsg() {
	dmesg 2>/dev/null | sed -n "s/.*version magic '[^']*' should be '\([^']*\)'.*/\1/p" | tail -n 1
}

device_vermagic() {
	local v
	v=$(vermagic_from_vendor) && [ -n "$v" ] && { echo "$v"; return 0; }
	v=$(vermagic_from_kmsg) && [ -n "$v" ] && { echo "$v"; return 0; }
	return 1
}

# 把设备 vermagic 原位写进 ko 的 .modinfo
# 偏移/长度来自 CI 生成的 opensesame.offset (busybox grep 无 -a/-b, 设备端不做二进制查找)
rewrite_ko_vermagic() {
	local v="$1" off oldlen
	[ -f "$KO" ] || return 1
	if [ -f "$KOOFF" ]; then
		off=$(cut -d' ' -f1 "$KOOFF")
		oldlen=$(cut -d' ' -f2 "$KOOFF")
	else
		# 兜底: 系统 toybox grep 通常支持 -b/-a; 不行就让用户重装最新模块
		off=$(grep -abo 'vermagic=' "$KO" 2>/dev/null | head -n 1 | cut -d: -f1)
		if [ -z "$off" ]; then
			log "定位不到 vermagic, 请重新安装最新版模块 (缺少 offset 文件)"
			return 1
		fi
		off=$(( off + 9 ))
		oldlen=$(grep -aoh 'vermagic=[ -~]*' "$KO" 2>/dev/null | head -n 1 | wc -c)
		oldlen=$(( oldlen - 1 ))
	fi
	if [ ${#v} -gt $oldlen ]; then
		# 占位放不下完整设备 vermagic 时, 缩短版本号前缀 (去掉 -androidxx 等后缀):
		# 两侧都有 modversions 时, 内核比对忽略第一个空格之前的版本号段
		t=${v#* }
		rel=${v%% *}
		v="${rel%%-*} $t"
		log "占位不足, 使用缩短版本号形式 (${#v} 字节)"
		if [ ${#v} -gt $oldlen ]; then
			log "仍放不下, 无法回写"
			return 1
		fi
	fi
	# 写入: 设备串 + NUL 填满原串长度 (含原结尾的 NUL)
	{ printf '%s' "$v"; $BB dd if=/dev/zero bs=1 count=$(( oldlen - ${#v} + 1 )) 2>/dev/null; } |
		$BB dd of="$KO" bs=1 seek=$off conv=notrunc 2>/dev/null || {
			log "vermagic 回写失败: $KO"
			return 1
		}
	log "vermagic 已回写: $v"
}

# Prepare the selected ko for a separate early loader, without executing insmod.
prepare_ko() {
	local v
	select_ko || return 1
	v=$(device_vermagic) || {
		log "拿不到设备 vermagic, 无法准备早期加载 ko"
		return 1
	}
	rewrite_ko_vermagic "$v" || return 1
	log "早期加载 ko 已准备: $KO"
	log "复制到 SukiSU Nova 指定的早期加载位置, 省略参数即请求全部启用"
}

# 加载: 选 ko -> 先直接试; 失败则学习 vermagic -> 回写 -> 重试
load_ko() {
	local v args
	if ! any_feature_enabled; then
		log "没有启用任何校验放行开关, 拒绝加载空模块"
		return 1
	fi
	if ! select_ko; then
		# ko 文件缺失时 select_ko 已给出具体原因, 这里只报 KMI 不识别的情况
		[ -n "$KMI" ] || log "没有适配本机内核 ($(uname -r)) 的 KMI, 请到仓库用 CI 构建对应 KMI 的模块包"
		return 1
	fi
	args=$(feature_args)
	$BB insmod "$KO" $args 2>/dev/null && return 0
	v=$(device_vermagic) || {
		log "拿不到设备 vermagic (vendor 模块和 kmsg 里都没有)"
		return 1
	}
	rewrite_ko_vermagic "$v" || return 1
	$BB insmod "$KO" $args
}

loaded() {
	grep -q "^$MODNAME[[:space:]]" /proc/modules 2>/dev/null
}
