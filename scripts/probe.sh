#!/bin/sh
# 设备侧支持性探测: 在设备 root shell 里运行 (sh probe.sh)
# 目的: 确认校验函数和 hooks_defend 观察入口是否存在
# 用法: adb push probe.sh /data/local/tmp/ && adb shell "su -c 'sh /data/local/tmp/probe.sh'"

echo "== 内核 =="
uname -a
echo
echo "== 关键符号 (/proc/kallsyms) =="
for s in same_magic check_version check_modinfo register_kprobe register_kretprobe; do
	if grep -qE " $s\$" /proc/kallsyms 2>/dev/null; then
		echo "  [存在] $s"
	else
		case "$s" in
			same_magic) echo "  [缺失] $s   <-- vermagic 开关不可用 (被内联)" ;;
			check_version) echo "  [缺失] $s   <-- CRC 开关不可用 (被内联或未包含)" ;;
			*) echo "  [缺失] $s" ;;
		esac
	fi
done
echo
echo "== 设备 vermagic 期望值 (从厂商模块读取) =="
for f in /vendor_dlkm/lib/modules/*.ko /vendor/lib/modules/*.ko /odm/lib/modules/*.ko; do
	[ -f "$f" ] || continue
	grep -aoh 'vermagic=[ -~]*' "$f" | head -n 1
	break
done
echo
echo "== 内核配置 =="
if [ -r /proc/config.gz ]; then
	zcat /proc/config.gz | grep -E "^CONFIG_(KPROBES|KRETPROBES|KALLSYMS|KALLSYMS_ALL|MODVERSIONS|MODULE_SIG_FORCE|ARM64)=" || echo "  (未匹配到相关配置)"
else
	echo "  (无 /proc/config.gz, 跳过)"
fi

echo
echo "== hooks_defend 加载状态 =="
if ! grep -E "^hooks_defend " /proc/modules 2>/dev/null; then
	echo "  (未在 /proc/modules 找到 hooks_defend; 提前观察需要在其初始化之前启用)"
fi
if [ -d /sys/module/opensesame/parameters ]; then
	echo "== OpenSesame 参数 =="
	for name in vermagic crc hooks_defend hooks_defend_seen hooks_defend_blocked hooks_defend_missed; do
		path="/sys/module/opensesame/parameters/$name"
		[ ! -r "$path" ] || echo "  $name=$(cat "$path")"
	done
fi
