# OpenSesame

> 芝麻开门 —— vermagic / CRC 放行与 hooks_defend 前置及后置处理

> 早期版本由 ZCode / GLM-5.3-Flash 协助开发；v0.4.x 起由 Codex 协助更新。
> 设备端实测与验证由项目所有者完成。

<div align="center">
  <img src="https://count.getloli.com/get/@ZRen277353-OpenSesame?theme=moebooru" alt="访问计数" />
  <br/>
  <sub>猫娘计数板 · 本页面被打开的次数</sub>
</div>

一个 SukiSU / KernelSU 模块，提供三个可独立控制的功能：

| 参数 | 默认值 | 作用 |
|---|---|---|
| `vermagic` | 1 | 让 `same_magic()` 返回成功 |
| `crc` | 1 | 让 `check_version()` 返回成功 |
| `hooks_defend` | 1 | 前置拦截新注册请求，并尝试后置停用已加载目标的静态模块加载探针 |

直接 `insmod opensesame.ko` 时，省略的功能参数均按 1 处理；单项传 0 可关闭。
WebUI 与加载脚本会显式传入三个开关，保留已保存的 0。`auto_start` 仍默认 0：
安装模块包本身不会执行 insmod。

- **独立开关**：参数、WebUI 和配置文件控制三个功能；某项初始化失败会记录错误并关闭该项，其他成功的功能继续工作；全部请求的功能均失败时加载报错。
- **后置处理**：v0.5.0 起，即使厂商模块已经加载，也会识别其静态加载探针并请求内核停用；前置监听仍保留。实际厂商固件尚待上机验证。
- **恢复边界**：vermagic / CRC 可动态恢复；后置处理会在关闭/卸载时尝试恢复本轮停用的探针，前置标记禁用的请求仍需重启恢复。
- **多 KMI**：GitHub Actions 构建 android14-6.1 / android13-5.15 / android14-5.15 / android15-6.6，模块包按 `uname -r` 选择 ko。
- **开机自启**：普通 `service.sh` 较晚运行且带原有熔断；SukiSU Nova 的独立提前加载不经过该脚本，也不受其熔断保护。

## 目录

- [工作原理](#工作原理)
- [演进历程: 这个模块是怎么一步步做出来的](#演进历程-这个模块是怎么一步步做出来的)
- [实战状态](#实战状态)
- [支持范围与 KMI 自动适配](#支持范围与-kmi-自动适配)
- [hooks_defend 前置及后置处理](#hooks_defend-前置及后置处理)
- [使用方法](#使用方法)
- [免解锁 (漏洞 root) 设备适用性](#免解锁-漏洞-root-设备适用性)
- [防 bootloop 设计](#防-bootloop-设计)
- [排查](#排查)
- [行为与恢复边界](#行为与恢复边界)
- [已知限制](#已知限制)
- [致谢](#致谢)

## 工作原理

### 一次 insmod 在内核里经历了什么

```
finit_module(2)
  └─ load_module()
       ├─ check_modinfo()        <- vermagic 比对在这里, 不过 -> -ENOEXEC
       │    └─ same_magic()      <- vermagic 开关的 kretprobe 目标
       ├─ check_version()        <- 符号 CRC 比对, CRC 开关的 kretprobe 目标
       ├─ 分配/重定位/解释 .gnu.linkonce.this_module 段
       ├─ mod_sysfs_setup()      <- sysfs 节点 + 模块依赖链表
       └─ do_one_initcall()      <- 模块 init
```

`same_magic()` 是上游内核的 vermagic 比对函数, 规则:

- 两侧都开 `CONFIG_MODVERSIONS` 时, 跳过第一个空格之前的内核版本号段
  (6.1.124 与 6.1.159 之争被忽略), 只比尾部标志串
  (`SMP preempt mod_unload modversions aarch64`);
- 否则整串比对, 一个字符都不能差。

厂商内核还常在 vermagic 里附加私有标签 (vivo 内核要求 `vivo` 标签),
外来驱动 (例如为 GKI 6.1.159 编译的闭源驱动) 拿到的 vermagic 与设备
内核整串对不上, 于是:

```
same_magic() -> false
  -> check_modinfo() -> -ENOEXEC
    -> insmod 报 "Exec format error"
```

v0.4.0 起，`vermagic` 与 `crc` 默认开启；显式传 0 可保留对应原始校验。
默认值只影响 OpenSesame 加载后的行为，不能帮助它自身通过加载前的检查。

### kretprobe 如何全局放行 (寄存器级细节)

```
                same_magic() 入口
                ┌───────────────┐
 insmod 调用 ──>│ BRK (kprobe)  │ 原指令被 kprobes 框架移走, 断点接管
                └───────┬───────┘
                        │  函数照常执行, 算出 false
                        ▼
                __kretprobe_trampoline
                        │  ret handler: regs->regs[0] = 1
                        ▼
                调用方读到的返回值 = 1 (true)
```

- 开关打开时调用 `register_kretprobe()` 挂在 `same_magic` / `check_version` 上;
- 返回 handler 只做一件事: `regs->regs[0] = 1`。arm64 的
  `__kretprobe_trampoline` 从 handler 看到的**同一份 pt_regs** 恢复
  x0-x30, 因此调用方读到的返回值恒为 true;
- 这两项功能只处理校验函数的返回值，不修改进程内存或 LSM;
- `rmmod` 后这两项 kretprobe 注销，校验函数恢复；`hooks_defend` 的恢复边界见下文。

**为什么不选别的方案:**

| 方案 | 问题 |
|---|---|
| `aarch64_insn_patch_text()` 硬改函数体 | 需要 stop_machine 停所有 CPU, 时序敏感 —— 本项目 v0.1.x 实测崩内核 (见演进历程) |
| 改 boot 镜像 / 重编内核 | 修改过内核的机器进不了任何刷机模式, 对这类设备等于强制变砖 |
| 逐个魔改驱动 ko 的 vermagic | 只治标, 改不了内核侧比对逻辑, 每换一个驱动都要重来 |

### ko 自身如何适配你的内核 (三道适配)

放行别人之前, ko 自己得先能加载进你的内核。三件事:

1. **KMI 自动选择**: 一体包内含各 KMI 的预编译 ko, 脚本按 `uname -r`
   匹配 (如 `6.1.145-android14-11-maybe-dirty` → android14-6.1);
2. **vermagic 运行时回写**: ko 里固化的是 CI 构建机的 vermagic, 与设备
   对不上。做法是 ksuinit 同款思路: 先试载 → 从设备学到真实 vermagic →
   原位回写 → 重试。学习来源两级: 先从厂商自带模块 (`/vendor_dlkm` 等
   下的 `.ko`) sed 提取, 兜底解析 kmsg 里的
   `version magic '..' should be '..'`。设备端 busybox 的 grep 没有
   `-a/-b`, 做不了二进制查找, 所以 CI 构建时就把 `vermagic=` 值的字节
   偏移/长度算好写进 offset 文件, 设备端只做 `dd`。占位放不下完整串时,
   利用 "MODVERSIONS 下版本号段被忽略" 的规则缩短前缀 (去掉
   `-androidxx` 后缀);
3. **struct module 布局**: 内核按**它自己的** `struct module` 布局去
   解释 ko 内嵌的 `.gnu.linkonce.this_module` 段 (init/exit 等指针都在
   里面), 布局不一致就会把函数指针当链表节点走, 直接 panic。本项目用
   [ddk](https://github.com/5ec1cff/ddk) (SakiSU 官方 LKM 同款构建环境)
   —— 同一套 GKI config + 工具链, 与 GKI/厂商内核天然对齐。v0.1.x 连续
   崩内核的根因就是这里, 见演进历程第 5 步。

### ABI 边界

vermagic 与符号 CRC 放行都不会修复 ABI 或结构体布局不兼容。
从 v0.4.0 起两项按需求默认开启；需要保留检查时显式传
`vermagic=0` / `crc=0`。第三方 ko 仍可能因签名、LSM、缺少符号等其他原因被拒绝。

## hooks_defend 前置及后置处理

本功能是针对“厂商模块通过 kprobe / kretprobe 拦截模块加载”的实现，
并未拿到当前 OriginOS 固件中的 `hooks_defend.ko`，因此不能保证适用于每个系统版本。
如果厂商使用 ftrace、inline hook、LSM 或独立校验代码，不在此探针处理范围内。后置处理覆盖已注册的静态探针，动态分配对象和后续显式重新启用需要另外验证。

前置路径保持原有顺序：

1. OpenSesame 注册模块通知和 `register_kprobe` / `register_kretprobe` 的入口观察探针。
2. 收到名称严格等于 `hooks_defend` 的 COMING 通知后，复制该模块的代码和数据地址范围。
   通知回调不调用探针注册/注销/禁用 API，也不保留外部 module 指针。
3. 新探针请求的结构体或处理函数属于这些范围时，在原注册函数执行前设置
   `KPROBE_FLAG_DISABLED`。这是内核注册 API 接受的标志；聚合探针由内核正常处理。
   **处理范围是该模块所属的全部 kprobe/kretprobe 请求，并不限于某个 insmod 函数。**
4. 回调只改待注册探针标志和计数，日志异步输出。不会遍历私有探针链表、调用
   `kallsyms_lookup_name` 或修改 PC。LIVE 时移除 init 地址范围，GOING 时清空所有范围。
5. 关闭监听时先阻止新处理，再注销通知和观察探针，最后同步取消日志工作。

v0.5.0 的后置路径独立执行：

1. 在工作队列中查找名称严格为 `hooks_defend` 的 LIVE 模块，先取得模块 kobject 引用，再取得模块引用，避免扫描过程中卸载。
2. 读取它永久保留的 `core_kallsyms`，仅检查有边界的静态对象符号。候选对象和回调必须归属该模块，探针地址必须匹配已解析的模块加载路径入口。
3. 通过内核 `disable_kprobe()` 处理候选；该 API 在内核探针锁内验证注册对象身份。只有返回成功且禁用标志实际置位，才记录为本次停用对象。不会直接修改私有探针链表或覆写函数机器码。
4. 最多保留 64 个由本轮从启用变为禁用的静态探针指针，同时持有厂商模块引用。原本就禁用的对象不会在关闭时被启用。
5. 关闭功能或卸载时取消工作，通过 `enable_kprobe()` 尝试恢复记录的对象，再释放模块引用。恢复失败单独计数。

后置处理不依赖用户空间 kallsyms 地址是否被隐藏。它依赖可解析的 `kallsyms_lookup_name`、`disable_kprobe` / `enable_kprobe` 和厂商静态对象符号；
这些 API 未必是 GKI 导出，代码通过临时禁用探针取得运行时查找入口，不向模块增加未保证导出的符号依赖。
只扫描永久模块内存，不追踪堆分配探针或内核私有注册链表。一次扫描完成后不会持续轮询已找到目标，也不自动压制后续 `enable_kprobe()`。
厂商暂时未出现或仍在初始化时，会继续等待；因此无需通过加载顺序来满足后置路径。

只读参数中的 `late_disabled > 0` 表示本轮确认停用过现有加载探针，仍需实际加载第三方 ko 验证结果。
`late_ready=1, late_disabled=0` 表示扫描完成但未确认可处理对象，不应显示为已解除检测。

注册语义参考 [Linux v6.1 kernel/kprobes.c](https://github.com/torvalds/linux/blob/v6.1/kernel/kprobes.c)
和 [Kprobes 文档](https://docs.kernel.org/trace/kprobes.html)。6.1 使用
`core_layout` / `init_layout`；6.4 起按 `mod->mem[]` 编译。

### 交给 SukiSU Nova 独立提前加载

先安装对应 KMI 的模块包，然后在设备 root shell 执行：

```sh
sh /data/adb/modules/opensesame/control.sh prepare
```

命令按设备 KMI 选择 ko，并用设备 vendor 模块的 vermagic 原位适配，**不执行 insmod**。
它会输出准备好的 ko 绝对路径。将该文件复制到你在 SukiSU Nova 中配置的独立提前加载位置，
若使用前置路径，仍应保证 OpenSesame 初始化完成后才开始初始化 `hooks_defend`；后置路径允许较晚加载。
不要把通用 CI ko 未经适配就当成适配设备的文件；匹配 vermagic 也不保证其他 ABI 条件满足。

加载参数示例：

```sh
# 省略参数：请求开启三项功能
insmod /path/to/opensesame.ko
# 仅请求 hooks_defend 前置及后置处理
insmod /path/to/opensesame.ko vermagic=0 crc=0 hooks_defend=1
# 三项均关闭，加载为空载模块
insmod /path/to/opensesame.ko vermagic=0 crc=0 hooks_defend=0
```

内核只读状态参数：

| 参数 | 含义 |
|---|---|
| `hooks_defend_seen` | 本轮监听是否观察到目标模块通知（重新开启监听会重置） |
| `hooks_defend_blocked` | 已设置禁用标志的注册请求总数；不代表注册成功数或完整放行成功 |
| `hooks_defend_missed` | 两个观察探针漏过的回调总数；非零表示覆盖不完整 |
| `hooks_defend_watching` | 两个观察探针是否已安装 |
| `hooks_defend_preexisting` | 安装监听时目标是否存在：1 是、0 未找到、-1 无法检查 |
| `hooks_defend_covered` | 最近一次目标 COMING 通知到达时，观察探针是否已就绪 |
| `hooks_defend_raced` | 本轮是否观察到初始化窗口覆盖不完整 |
| `hooks_defend_error` | 最近一次监听安装的错误码；成功为 0 |
| `hooks_defend_watch_ms` / `hooks_defend_coming_ms` / `hooks_defend_live_ms` / `hooks_defend_going_ms` | 本轮相关事件的开机毫秒时间；尚未记录为 0 |
| `hooks_defend_session_blocked` | 本轮监听中标记禁用的请求数；累计总数仍由 blocked 给出 |
| `hooks_defend_late_ready` | 后置静态对象扫描是否完成 |
| `hooks_defend_late_error` | 后置安装或扫描错误码；成功为 0 |
| `hooks_defend_late_disabled` | 本轮确认停用并持有引用的现有加载探针数；关闭后清零 |
| `hooks_defend_late_candidates` / `hooks_defend_late_symbols` / `hooks_defend_late_targets` | 候选探针、被扫描静态对象、可解析加载入口数 |
| `hooks_defend_late_scan_ms` | 本轮扫描完成的开机毫秒时间 |
| `hooks_defend_late_restore_errors` | 恢复本轮后置改动时的失败次数 |

```sh
grep -H . /sys/module/opensesame/parameters/hooks_defend*
dmesg | grep -E 'opensesame|hooks_defend'
```

`seen=1, blocked=0` 不能说明检测已关闭；可能用了其他机制、请求已经禁用，或注册早于观察。
从 v0.4.1 起，启动监听时用模块 kset 的引用计数接口检查目标是否已经存在，仅记录存在性；
该前置存在性检查不是对其他模块加载的原子快照。v0.5.0 的后置工作另外取得模块引用，识别并处理已注册的静态加载探针。
`covered=1` 仅表示 COMING 到达时两个观察探针已准备好，仍需结合 missed、raced 和实际加载结果判断。

WebUI 和 `control.sh status` 会区分等待目标、目标已加载但未覆盖初始化、安装失败、
初始化竞态、已覆盖但没有处理请求，以及已处理请求。缺少新版参数显示 unknown，不视为 0。
运行中的 ko 提供独立版本号，避免与管理模块的版本混淆。

服务在发现 ko 已由外部加载器装入后也会保存 `runtime-state.txt` 和相关 `runtime-kernel.log`，
不依赖管理模块的自动加载开关。也可手动执行 `control.sh snapshot` 保存当前状态。
这不改变 SukiSU 的加载阶段，也不能把一个较晚的加载动作变成早期加载。
`hooks_defend=0` 停止两条路径，尝试恢复本轮后置停用的对象并释放模块引用；前置标记禁用的请求仍建议重启恢复。
持有后置对象期间，厂商模块的正常卸载会因引用而被阻止。若厂商之后主动重新启用探针，不在本次单轮扫描的覆盖范围内。

如果启动日志显示厂商从第一阶段 ramdisk 的 `/lib/modules/hooks_defend.ko` 加载，
而常规采集包没有包含它，可以运行独立的厂商代码采集脚本：

```sh
su -c 'sh /sdcard/Download/collect-hooks-defend.sh'
# 安装包内也包含同一脚本
su -c 'sh /data/adb/modules/opensesame/collect-hooks-defend.sh'
```

脚本优先复制可读的 `hooks_defend.ko`；找不到时，只读导出**当前槽位**的 `vendor_boot`
供电脑离线提取 ramdisk。它不刷写分区、不加载或卸载模块、不修改内核参数。
输出 `/sdcard/Download/OpenSesame-vendor-*.tar.gz`（gzip 不可用时为 `.tar`），包含源路径、
boot ID、当前观察器状态和校验和。镜像上限 256 MiB，复制前检查空间，复制后验证长度；
槽位不明、当前槽位缺失或镜像头不符时停止，不会改选另一槽位。
这份材料用于确认厂商的具体拦截机制，不代表当前模块已经关闭其检测。

## 演进历程: 这个模块是怎么一步步做出来的

### 第 0 步 · 问题与约束

设备: vivo PD2339M / iQOO Neo9S Pro (MT6989), 内核
`6.1.124-android14-11-maybe-dirty`, 通过 SakiSU 修补 init_boot 获得
LKM 方式 root。目标: 加载一套闭源驱动 (为 GKI 6.1.159 构建, 而且被加壳
在二进制里运行时动态解出 insmod, 拿不到独立 ko 文件), 全部报
`Exec format error` —— vermagic 比对不过。

约束把可行域压得很窄:

- 没有内核源码, 没有驱动源码;
- 没有本地工具链, **所有编译必须走 GitHub Actions 云端**;
- 内核镜像一旦被修改, 设备进不了任何刷机模式, **等于强制变砖** ——
  只能运行时热修补。

于是唯一的路线: 云端构建一个"能加载进这个内核"的 ko, 加载后从内核
内部放行 vermagic 校验。

### 第 1 步 · 云端构建第一个 ko (连踩三坑)

最初自搭 modules_prepare 环境 (拉 GKI config + clang), CI 连报三错:

| 坑 | 原因 | 解法 |
|---|---|---|
| modules_prepare 失败 | gki_defconfig 引用私有仓库的证书文件 | 清空 `SYSTEM_TRUSTED_KEYS` / `SYSTEM_REVOCATION_KEYS` |
| ko 体积异常/依赖 BTF | `DEBUG_INFO_BTF(_MODULES)` 需要 vmlinux 的 BTF | 关闭 |
| utsrelease 超长 | `include/generated/utsrelease.h` 有 64 字符上限 | 缩短 LOCALVERSION (总 release 压到 61 字符) |

ko 构建出来了, 但在设备上一点执行就崩 (第 3 步)。

### 第 2 步 · 设备端 vermagic 回写基建

设备 vermagic 拿不到编译期 (没有内核源码), 只能运行时学。先撞上的坑
是模块环境自带的 busybox **grep 没有 `-a/-b`**, 无法在二进制里定位
vermagic —— 解法是 CI 构建时算好 `vermagic=` 值的字节偏移和长度, 写进
offset 文件随包分发, 设备端只做 `dd` 原位写入。学习来源做成两级兜底:
厂商自带模块 sed 提取 → kmsg 解析。这样"试载 → 学 vermagic → 回写 →
重试"的流水线就绪了。

### 第 3 步 · 全局放行第一版: 文本补丁 → 崩

- v0.1.1: 用 `aarch64_insn_patch_text()` 把 `same_magic` 入口改成恒返 1
  —— 点执行后手机卡死 → 黑屏 → 自动重启, 百分百复现;
- 一度怀疑是脚本里的 `dd` 危险, 排查后确认 `dd` 只写模块目录里的文件,
  与崩溃无关; 崩的是内核态的 patch_text 路径;
- v0.1.2: 换成 kretprobe (官方 API, 不手工改内核内存) → **同样的崩**;
- v0.1.3: 加并发锁 (防双脚本竞争) + strip 调试段 → **依然同样的崩**。

三次崩溃症状完全一致, 证明崩点与放行手段无关 —— **ko 自身在加载过程
中就崩了**, 问题出在构建产物本身, 不在补丁方式。

### 第 4 步 · pstore 取证

崩溃现场从 `/sys/fs/pstore/console-ramoops` 拿到: panic 在
`mod_sysfs_setup+0x208`, 指令 `ldr x0, [x8, #0xf0]`,
`x8 = 0xb000000097501bd4` —— 明显不是合法内核地址。`mod_sysfs_setup`
负责建立模块 sysfs 节点和模块依赖链表: 内核在把 ko 里的某个数据**当
链表走**。最大嫌疑: ko 内嵌的 `.gnu.linkonce.this_module` 段
(`struct module` 实例, init/exit 指针都在里面)。

### 第 5 步 · 拆 boot 镜像, 定位根因

没有内核源码, 就从设备自己身上取证据:

1. 拿到原厂 `boot_b.im`, 解析 boot 头, kernel 是 LZ4-legacy 压缩
   (魔数 `0x184C2102`), 解出 Image;
2. `vmlinux-to-elf` 生成带 kallsyms 的 `vmlinux.elf`;
3. 确认 `same_magic` 在 `0xffffffc00818b2a4`, 未被内联、无 CFI 保护
   —— kretprobe 路线本身没问题;
4. 对比我们 ko 的 this_module 段重定位: init/exit 指针落在偏移
   **0x3c8**; 而在 vivo 内核的 `struct module` 布局里, 0x3c8 是
   `target_list` (模块依赖链表) 字段。

**完整因果链**: 自搭环境的内核编译选项与 vivo 内核有差异 → `struct
module` 布局不一致 → 内核按自己的布局解释 ko 的 this_module 段 →
`add_usage_links()` 遍历依赖链表时, 把错位落进 `target_list` 的 init
函数指针当成链表节点解引用 → panic。**布局, 就是根因。**

### 第 6 步 · 换 ddk, 一次成功

换用 [ddk](https://github.com/5ec1cff/ddk) —— SakiSU 官方 LKM 的同款
构建环境 (同一套 GKI config + 工具链 + kdir)。逻辑很简单: SakiSU 的
ksu.ko 能在这台机器上跑, 同款环境构建的 ko 布局必然兼容。复测确认
ddk 构建的 this_module 重定位 (init@0x170, exit@0x3d8) 与 vivo 内核
对齐。结果: **模块加载成功, 为 GKI 6.1.159 编译的闭源驱动直接 insmod
成功** —— 项目目标达成, 全程未触碰任何分区。

### 第 7 步 · 多 KMI 自动适配 (v0.2.0)

"这个模块只能我的手机用吗?" —— ddk 本就支持按 KMI 构建官方 GKI:

- CI 矩阵为 android14-6.1 / android13-5.15 / android14-5.15 /
  android15-6.6 各出一个 ko;
- `package-all` 作业把全部 ko 汇总进一体包 (`kos/` 目录), 设备端
  `select_ko()` 按 `uname -r` 自动选择;
- 工程化: action.sh 手动开关 / service.sh 自启 (默认关, 带熔断) /
  加载流程并发锁; 发布 v0.2.0 Release (5 资产 + SHA-256)。

顺带踩坑: `download-artifact@v4` 会自动解包, 汇总作业一开始还想再解
第二层 zip, 报 "no item named ... in the archive"。

### 第 8 步 · 社区反馈修复 (v0.2.1)

同机型用户 OTA 到 `6.1.145` 后报「没有适配本机内核的 ko」—— KMI 明明
还是 android14-6.1, 不该报。真因: 他装的是**单 KMI 包** (ko 在模块根
目录), 而 v0.2.0 的加载脚本只认一体包的 `kos/` 布局。修复:

- `select_ko()` 双布局回退 (kos/ 优先, 根目录兜底);
- 报错细分: 「KMI 不识别」与「模块目录里找不到 ko 文件」分开提示;
- vermagic 缩短前缀改为取设备真实 release, 不再硬编码。

同时印证了 GKI 的承诺: **同 KMI 小版本 OTA (6.1.124 → 6.1.145) 无需
新 ko**, ko 通用。

### 第 9 步 · WebUI 与 CRC 开关 (v0.3.0)

加入 `check_version()` kretprobe 与 WebUI 控制页:

- 内核模块暴露 `vermagic` / `crc` 两个 bool 参数, 默认都是 0;
- WebUI 开关写入 `/data/adb/modules/opensesame/config.conf`, 模块已加载时
  同步写 sysfs 参数, 立即生效;
- 开机自启改为独立开关, 只在 `auto_start=1` 且至少一个校验开关打开时加载;
- WebUI 下方展示脚本日志与 `dmesg` 中的 opensesame 内核日志。

## 实战状态

以下是旧版 vermagic 功能的历史设备记录，不代表 v0.4.0 的 hooks_defend 功能已经验证。

| 设备 | 内核 | 状态 |
|---|---|---|
| vivo PD2339M / iQOO Neo9S Pro (MT6989) | 6.1.124-android14-11-maybe-dirty | 模块加载成功, 为 6.1.159 GKI 编译的闭源驱动成功加载 |
| 其他 GKI 设备 | 见支持范围 | 理论可用, 欢迎实测反馈 issue |

## 支持范围与 KMI 自动适配

- 架构: arm64, GKI 内核;
- **同 KMI 内小版本 OTA (如 6.1.124 → 6.1.145) 不需要新 ko**: GKI 承诺
  同 KMI 分支 ABI 稳定, 加载脚本按 `uname -r` 自动选择; 跨 KMI 才需要
  对应 KMI 的 ko。

| KMI | 状态 |
|---|---|
| android14-6.1 | 预编译, 实战验证 |
| android13-5.15 | 预编译 |
| android14-5.15 | 预编译 |
| android15-6.6 | 预编译 |
| android12-5.10 / android13-5.10 / android16-6.12 | ddk 支持, 未纳入矩阵, 需要时在 workflow 里追加 |

前提: 内核启用 CONFIG_KPROBES, 且 kallsyms 保留对应目标符号。
`vermagic` 需要 `same_magic`，`crc` 需要 `check_version`，`hooks_defend`
前置路径需要模块通知以及可探测的 `register_kprobe` / `register_kretprobe`，后置路径需要上述运行时查找与静态对象符号。两条路径可独立降级；均不可用才关闭该功能。若符号被内联
或禁止探测，对应路径记录失败；其他成功的功能仍可使用。不确定请跑探测脚本:

```bash
adb push scripts/probe.sh /data/local/tmp/
adb shell "su -c 'sh /data/local/tmp/probe.sh'"
```

## 使用方法

1. **所有内核构建只在 GitHub Actions 进行**：push 到 `main` 或手动 workflow_dispatch。
   下载 `OpenSesame-all-kmi` 一体包或与设备匹配的 `OpenSesame-<kmi>` 单 KMI 包。
2. 在 SukiSU / KernelSU 管理器安装。三项功能默认开启，开机自启默认关闭。
3. WebUI 可设置 vermagic、CRC 和 hooks_defend，再点「加载模块」应用。
   脚本对三个开关都传入明确的 0/1；配置文件已有的 0 会保留。
4. `hooks_defend` 需要提前加载时，按上节使用 `control.sh prepare` 准备 ko，
   由 SukiSU Nova 单独管理加载时机。v0.5.0 的普通 WebUI 加载也会尝试后置处理。
5. 在 WebUI 查看活动参数、目标模块观察状态、注册处理计数和内核日志。

## 免解锁 (漏洞 root) 设备适用性

OpenSesame 本质是"以 root 身份执行 `insmod opensesame-<KMI>.ko`",
**不关心 root 的来源**。靠内核漏洞加载 LKM (如 ksu.ko) 拿到 root 的
免解锁设备, 与解锁 BL 的设备对模块而言环境一致:

- 能被漏洞塞进 ksu.ko 的内核, 必然满足本模块的全部前提 (CONFIG_MODULES
  开启、无签名强制、kprobe 可用) —— 两者的门槛是同一层;
- KernelSU 系 su 是内核态放行的, 授予 CAP_SYS_MODULE + SELinux 放行,
  模块脚本 insmod 的权限路径与加载 ksu.ko 本身一致;
- 模块布局: ddk 按标准 GKI 配置编译, 锁 BL 设备跑的就是原厂 GKI, 布局
  天然匹配。

差异点: 有管理器就正常刷模块 zip (service.sh 自启可用); 纯漏洞环境
没有模块管理器的话, 解压 zip 手动 `insmod kos/opensesame-xxx.ko` 同样
生效, 只是每次重启后需手动重新加载 (ko 是内存态的, 重启即失效, 这反而
是安全网)。

## 防 bootloop 设计

普通模块包的 `service.sh` 仍默认不自动加载，开启后延迟 20 秒执行。
连续两次留下未稳定加载标记会跳过后续自动加载；脚本加载流程使用并发锁。
这是原有脚本的尽力保护，不等于保证系统可恢复。

**SukiSU Nova 的独立提前加载不经过该脚本，其加载顺序和失败处理由外部加载器负责。**
内核功能只作用于当前运行的内核，不写 boot 或系统分区。

## 排查

出现无效果时，先复现第三方 ko 的加载失败，再执行安装包里的收集器：

```sh
su -c 'sh /data/adb/modules/opensesame/collect-logs.sh'
```

独立下载脚本时也可运行 `sh /sdcard/Download/collect-logs.sh`（root shell）。
压缩包默认写到 `/sdcard/Download`，收集当前参数、已保存的运行快照、SukiSU 的
`/data/adb/ksu/log/dmesg.log` 及 `dmesg.old.log`、相关日志和能找到的目标 ko。
脚本不加载/卸载模块、不修改内核参数、不挂载 debugfs、不清理日志。
用 `--no-module-copy` 可关闭二进制复制，`--module-file /path/to/hooks_defend.ko`
可指定额外文件。内核日志可能包含设备标识，发回前可自行检查压缩包。

```bash
su -c 'dmesg | grep opensesame'        # 模块自身日志
su -c 'cat /sys/fs/pstore/console-ramoops-0 | tail -c 6000'   # 上次崩溃现场
```

常见失败:

- `vermagic unavailable` = 检查 same_magic 是否存在、是否被内联或禁止探测;
- `CRC unavailable` = 检查 check_version 符号与 kretprobe 支持;
- `hooks_defend disabled after initialization error` = 前置与后置路径均无法安装，查看两个 error 参数;
- `hooks_defend: late setup unavailable` = 后置入口无法解析或被禁止探测；查看 late_error;
- `late scan ready` 且 `disabled=0` = 未确认可处理静态加载探针，需要厂商 ko 定位实际机制;
- `disagrees about version of symbol` = CRC 开关未打开, 驱动 ABI 与内核
  不兼容, 被内核正确拦截;
- `模块目录里找不到 ko 文件` = 装了 v0.2.0 及更早的**单 KMI 包**
  (旧版加载脚本只认一体包的 kos/ 布局) —— 更新模块到 v0.2.1+,
  或改装 `OpenSesame-all-kmi` 一体包;
- `没有适配本机内核 (...) 的 KMI` = uname -r 未匹配任何 KMI 模式,
  到仓库用 CI 构建对应 KMI 的模块包。

## 行为与恢复边界

vermagic / CRC 的 kretprobe 返回处理函数只改返回寄存器。
hooks_defend 观察探针只修改归属已匹配厂商模块的待注册探针 flags。
模块通知复制地址范围，异步工作输出日志；后置工作检查有模块引用保护的静态对象，调用内核停用 API。不会扫描或修改用户进程内存。

卸载会移除 OpenSesame 自己的探针并恢复 vermagic / CRC 的原始检查，
并尝试恢复本轮后置停用的对象；前置标记禁用的请求仍需重启恢复，也不会卸载其他已加载的驱动。
重启会重新执行系统原始加载流程。模块不会隐藏自身，不能保证任何第三方软件的检测结果。

## 已知限制

- 各厂商对 GKI 的魔改程度不同, 结构体布局极端偏离 GKI 的内核上, ko 自身
  可能无法加载 (实测 case: 见演进历程第 5 步的 pstore 分析);
- `same_magic` 或 `check_version` 被内联时, 对应开关不可用;
- 放行 vermagic 后, 加载来源不明的 `.ko` 风险自担; 打开 CRC 开关后,
  原本会被 ABI 指纹挡住的模块也可能进入内核;
- 加载期间在 /proc/modules 可见, 不做隐藏;
- 仅用于自有设备的实验与研究, 请遵守当地法律法规。

## 目录结构

```
open-sesame/
├── kernel/                    # 内核补丁模块源码 (ddk 云端矩阵构建)
│   ├── opensesame.c           # 校验返回控制 / 前置观察 / 状态参数
│   ├── hooks_defend_late.h    # 后置静态加载探针识别 / 停用 / 恢复
│   └── Makefile
├── module/                    # SakiSU/KernelSU 模块
│   ├── module.prop
│   ├── customize.sh           # 安装脚本 (arm64 检查)
│   ├── common.sh              # 配置读写 / KMI 识别 / vermagic 学习回写 / 加载
│   ├── control.sh             # 状态 / 开关 / 加载 / ko 准备 / 日志
│   ├── action.sh              # 「操作」按钮: 手动加载/卸载
│   ├── service.sh             # 开机自动加载 (默认关, 带熔断)
│   ├── webroot/               # KernelSU 模块 WebUI
│   └── uninstall.sh
├── scripts/
│   ├── probe.sh               # 设备侧支持性自测 (符号/vermagic/配置)
│   ├── collect-logs.sh         # 运行状态 / 保存的开机日志 / 厂商 ko 收集
│   └── patch_boot.py          # (已废弃的) boot 镜像补丁器, 留档
└── .github/workflows/build.yml  # ddk 矩阵构建 + 一体包汇总
```

## 致谢

- vermagic 运行时适配思路来自
  [SakiSU](https://github.com/XingChenRS/SakiSU) 的 ksuinit;
- 构建环境来自 [5ec1cff/ddk](https://github.com/5ec1cff/ddk)
  (SakiSU 官方 LKM 同款);
- 内核取证工具: [vmlinux-to-elf](https://github.com/marin-m/vmlinux-to-elf)
  (从设备 boot 镜像还原 kallsyms)。

## License

GPL-2.0-only
