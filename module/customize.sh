#!/bin/sh
# OpenSesame 安装脚本 (KernelSU/SakiSU 兼容 Magisk 风格安装环境)

if [ "$ARCH" != "arm64" ]; then
	abort "! 仅支持 arm64 设备"
fi

ui_print "- OpenSesame: vermagic / CRC 放行与 hooks_defend 提前监听"
ui_print "- 支持 arm64 GKI: 5.10/5.15/6.1/6.6/6.12 各 KMI (一体包自动匹配)"
ui_print "- 要求 kallsyms 保留 same_magic / check_version 符号"
ui_print "-   不确定请先用仓库 scripts/probe.sh 自测"
ui_print "- 功能默认全部开启, 开机自启默认关闭"
ui_print "- 直接 insmod 不传参数也请求全部启用, 单项传 0 可关闭"
ui_print "- hooks_defend 功能要求本 ko 先于 hooks_defend 初始化"
ui_print "- 早期加载请由 SukiSU Nova 配置; service.sh 不保证先后顺序"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/action.sh"  0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/common.sh" 0 0 0755
set_perm "$MODPATH/control.sh" 0 0 0755
set_perm "$MODPATH/opensesame.ko" 0 0 0644
