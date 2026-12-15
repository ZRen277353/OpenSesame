// SPDX-License-Identifier: GPL-2.0
/*
 * OpenSesame - arm64 GKI module-loading controls.
 *
 * Omitted parameters default to enabled. Explicit vermagic=0, crc=0 and
 * hooks_defend=0 are respected, including when set through sysfs.
 *
 * The hooks_defend observer must be installed BEFORE that module starts
 * initialization. It marks its NEW kprobe/kretprobe requests disabled; it
 * copies address ranges. The post-load path uses pinned, static probe objects
 * and the kernel disable/enable APIs; it never changes private probe lists.
 * See README.md for the supported mechanism and restoration limitations.
 */

#define pr_fmt(fmt) KBUILD_MODNAME ": " fmt

#include <linux/atomic.h>
#include <linux/err.h>
#include <linux/jiffies.h>
#include <linux/kprobes.h>
#include <linux/kobject.h>
#include <linux/ktime.h>
#include <linux/kstrtox.h>
#include <linux/module.h>
#include <linux/moduleparam.h>
#include <linux/mutex.h>
#include <linux/ratelimit.h>
#include <linux/sched.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/version.h>
#include <linux/workqueue.h>

static bool opensesame_vermagic_enabled = true;
static bool opensesame_crc_enabled = true;
static bool opensesame_hooks_defend_enabled = true;
static bool opensesame_vermagic_registered;
static bool opensesame_crc_registered;
static bool opensesame_initialized;
static DEFINE_MUTEX(opensesame_lock);

/* Only copied address ranges are shared with probe handlers. */
struct opensesame_module_range {
	unsigned long base;
	unsigned long size;
};

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
#define OPENSESAME_MODULE_RANGES MOD_MEM_NUM_TYPES
#else
#define OPENSESAME_MODULE_RANGES 2
#endif

static struct opensesame_module_range
	opensesame_defend_ranges[OPENSESAME_MODULE_RANGES];
static DEFINE_SPINLOCK(opensesame_defend_lock);
static bool opensesame_defend_watching;
static bool opensesame_defend_seen;
static bool opensesame_defend_covered;
static bool opensesame_defend_raced;
/* -1 means the module kset was unavailable, not that the target was absent. */
static int opensesame_defend_preexisting = -1;
static int opensesame_defend_error;
static unsigned long opensesame_defend_watch_ms;
static unsigned long opensesame_defend_coming_ms;
static unsigned long opensesame_defend_live_ms;
static unsigned long opensesame_defend_going_ms;
static atomic_long_t opensesame_defend_blocked = ATOMIC_LONG_INIT(0);
static atomic_long_t opensesame_defend_session_blocked = ATOMIC_LONG_INIT(0);

static unsigned long opensesame_boot_ms(void)
{
	return (unsigned long)ktime_to_ms(ktime_get_boottime());
}

#include "hooks_defend_late.h"

static int opensesame_defend_present(void)
{
	struct kset *set = THIS_MODULE->mkobj.kobj.kset;
	struct kobject *target;

	if (!IS_ENABLED(CONFIG_SYSFS) || !set)
		return -1;
	/* Only check existence through the refcounted public kobject API. */
	target = kset_find_obj(set, "hooks_defend");
	if (!target)
		return 0;
	kobject_put(target);
	return 1;
}

static void opensesame_defend_report(struct work_struct *work)
{
	pr_info_ratelimited("hooks_defend: seen=%u covered=%u raced=%u, session disabled requests=%ld\n",
		READ_ONCE(opensesame_defend_seen),
		READ_ONCE(opensesame_defend_covered),
		READ_ONCE(opensesame_defend_raced),
		atomic_long_read(&opensesame_defend_session_blocked));
}
static DECLARE_WORK(opensesame_defend_work, opensesame_defend_report);

static int opensesame_defend_module_notify(struct notifier_block *nb,
					  unsigned long action, void *data)
{
	struct module *mod = data;
	unsigned long flags;
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
	unsigned int i;
#endif

	if (strcmp(mod->name, "hooks_defend"))
		return NOTIFY_DONE;
	if (action != MODULE_STATE_COMING && action != MODULE_STATE_LIVE &&
	    action != MODULE_STATE_GOING)
		return NOTIFY_DONE;

	spin_lock_irqsave(&opensesame_defend_lock, flags);
	memset(opensesame_defend_ranges, 0, sizeof(opensesame_defend_ranges));
	WRITE_ONCE(opensesame_defend_seen, true);
	if (action == MODULE_STATE_COMING) {
		WRITE_ONCE(opensesame_defend_coming_ms, opensesame_boot_ms());
		WRITE_ONCE(opensesame_defend_covered,
			  READ_ONCE(opensesame_defend_watching));
		if (!READ_ONCE(opensesame_defend_watching))
			WRITE_ONCE(opensesame_defend_raced, true);
	} else if (action == MODULE_STATE_LIVE) {
		WRITE_ONCE(opensesame_defend_live_ms, opensesame_boot_ms());
		if (!READ_ONCE(opensesame_defend_covered))
			WRITE_ONCE(opensesame_defend_raced, true);
	} else {
		WRITE_ONCE(opensesame_defend_going_ms, opensesame_boot_ms());
	}
	if (action != MODULE_STATE_GOING) {
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
		for (i = 0; i < MOD_MEM_NUM_TYPES; i++) {
			if (action == MODULE_STATE_LIVE && mod_mem_type_is_init(i))
				continue;
			opensesame_defend_ranges[i].base =
				(unsigned long)mod->mem[i].base;
			opensesame_defend_ranges[i].size = mod->mem[i].size;
		}
#else
		opensesame_defend_ranges[0].base =
			(unsigned long)mod->core_layout.base;
		opensesame_defend_ranges[0].size = mod->core_layout.size;
		if (action == MODULE_STATE_COMING) {
			opensesame_defend_ranges[1].base =
				(unsigned long)mod->init_layout.base;
			opensesame_defend_ranges[1].size = mod->init_layout.size;
		}
#endif
	}
	spin_unlock_irqrestore(&opensesame_defend_lock, flags);

	/* No probe API or sleeping lock is used in this notifier. */
	schedule_work(&opensesame_defend_work);
	return NOTIFY_OK;
}

static struct notifier_block opensesame_defend_notifier = {
	.notifier_call = opensesame_defend_module_notify,
};

static bool opensesame_defend_owns(unsigned long object,
				  unsigned long handler, unsigned long other)
{
	unsigned long flags;
	unsigned int i;
	bool owned = false;

	if (!READ_ONCE(opensesame_defend_watching))
		return false;

	spin_lock_irqsave(&opensesame_defend_lock, flags);
	for (i = 0; i < ARRAY_SIZE(opensesame_defend_ranges); i++) {
		const struct opensesame_module_range *range =
			&opensesame_defend_ranges[i];

		if (!range->base || !range->size)
			continue;
		/* Subtraction avoids overflow at the end of an address range. */
		if ((object >= range->base && object - range->base < range->size) ||
		    (handler >= range->base && handler - range->base < range->size) ||
		    (other >= range->base && other - range->base < range->size)) {
			owned = true;
			break;
		}
	}
	spin_unlock_irqrestore(&opensesame_defend_lock, flags);
	return owned;
}
NOKPROBE_SYMBOL(opensesame_defend_owns);

static void opensesame_defend_disable_request(struct kprobe *kp)
{
	unsigned int flags = READ_ONCE(kp->flags);

	if (flags & KPROBE_FLAG_DISABLED)
		return;

	/*
	 * register_kprobe() explicitly accepts KPROBE_FLAG_DISABLED. This runs
	 * before registration, while the caller owns kp, and only changes the
	 * incoming request. The normal kernel API handles probe aggregation.
	 * No pointer is kept after the callback; no probe API is called here.
	 */
	WRITE_ONCE(kp->flags, flags | KPROBE_FLAG_DISABLED);
	atomic_long_inc(&opensesame_defend_blocked);
	atomic_long_inc(&opensesame_defend_session_blocked);
	schedule_work(&opensesame_defend_work);
}
NOKPROBE_SYMBOL(opensesame_defend_disable_request);

static int opensesame_defend_kprobe_handler(struct kprobe *observer,
					   struct pt_regs *regs)
{
	struct kprobe *kp = (struct kprobe *)regs->regs[0];

	if (kp && opensesame_defend_owns((unsigned long)kp,
			(unsigned long)READ_ONCE(kp->pre_handler),
			(unsigned long)READ_ONCE(kp->post_handler)))
		opensesame_defend_disable_request(kp);
	return 0;
}
NOKPROBE_SYMBOL(opensesame_defend_kprobe_handler);

static int opensesame_defend_kretprobe_handler(struct kprobe *observer,
					      struct pt_regs *regs)
{
	struct kretprobe *rp = (struct kretprobe *)regs->regs[0];

	/* register_kretprobe() later replaces kp.pre_handler with a kernel one. */
	if (rp && opensesame_defend_owns((unsigned long)rp,
			(unsigned long)READ_ONCE(rp->handler),
			(unsigned long)READ_ONCE(rp->entry_handler)))
		opensesame_defend_disable_request(&rp->kp);
	return 0;
}
NOKPROBE_SYMBOL(opensesame_defend_kretprobe_handler);

static struct kprobe opensesame_defend_kp = {
	.symbol_name = "register_kprobe",
	.pre_handler = opensesame_defend_kprobe_handler,
};
static struct kprobe opensesame_defend_rp = {
	.symbol_name = "register_kretprobe",
	.pre_handler = opensesame_defend_kretprobe_handler,
};

static void opensesame_defend_clear_ranges(void)
{
	unsigned long flags;

	spin_lock_irqsave(&opensesame_defend_lock, flags);
	memset(opensesame_defend_ranges, 0, sizeof(opensesame_defend_ranges));
	spin_unlock_irqrestore(&opensesame_defend_lock, flags);
}

static int opensesame_defend_start(void)
{
	unsigned long flags;
	int ret;

	spin_lock_irqsave(&opensesame_defend_lock, flags);
	WRITE_ONCE(opensesame_defend_seen, false);
	WRITE_ONCE(opensesame_defend_covered, false);
	WRITE_ONCE(opensesame_defend_raced, false);
	WRITE_ONCE(opensesame_defend_watch_ms, 0);
	WRITE_ONCE(opensesame_defend_coming_ms, 0);
	WRITE_ONCE(opensesame_defend_live_ms, 0);
	WRITE_ONCE(opensesame_defend_going_ms, 0);
	memset(opensesame_defend_ranges, 0, sizeof(opensesame_defend_ranges));
	spin_unlock_irqrestore(&opensesame_defend_lock, flags);
	atomic_long_set(&opensesame_defend_session_blocked, 0);
	WRITE_ONCE(opensesame_defend_error, 0);
	WRITE_ONCE(opensesame_defend_preexisting, opensesame_defend_present());

	ret = register_module_notifier(&opensesame_defend_notifier);
	if (ret)
		goto err_record;
	opensesame_defend_kp.addr = NULL;
	opensesame_defend_kp.flags = 0;
	ret = register_kprobe(&opensesame_defend_kp);
	if (ret)
		goto err_notifier;
	opensesame_defend_rp.addr = NULL;
	opensesame_defend_rp.flags = 0;
	ret = register_kprobe(&opensesame_defend_rp);
	if (ret)
		goto err_kprobe;

	/* A target may appear before notifier registration, with no event received. */
	if (READ_ONCE(opensesame_defend_preexisting) != 1 &&
	    opensesame_defend_present() == 1 &&
	    !READ_ONCE(opensesame_defend_coming_ms))
		WRITE_ONCE(opensesame_defend_preexisting, 1);

	spin_lock_irqsave(&opensesame_defend_lock, flags);
	WRITE_ONCE(opensesame_defend_watch_ms, opensesame_boot_ms());
	WRITE_ONCE(opensesame_defend_watching, true);
	spin_unlock_irqrestore(&opensesame_defend_lock, flags);
	pr_info("hooks_defend observer ready at %lu ms; target present at start=%d\n",
		READ_ONCE(opensesame_defend_watch_ms),
		READ_ONCE(opensesame_defend_preexisting));
	if (READ_ONCE(opensesame_defend_preexisting) == 1)
		pr_warn("hooks_defend existed before observer setup; early path did not cover existing registrations\n");
	return 0;

err_kprobe:
	unregister_kprobe(&opensesame_defend_kp);
err_notifier:
	unregister_module_notifier(&opensesame_defend_notifier);
	cancel_work_sync(&opensesame_defend_work);
	opensesame_defend_clear_ranges();
err_record:
	WRITE_ONCE(opensesame_defend_error, ret);
	return ret;
}

static void opensesame_defend_stop(void)
{
	if (!READ_ONCE(opensesame_defend_watching))
		return;

	WRITE_ONCE(opensesame_defend_watching, false);
	unregister_module_notifier(&opensesame_defend_notifier);
	unregister_kprobe(&opensesame_defend_rp);
	unregister_kprobe(&opensesame_defend_kp);
	cancel_work_sync(&opensesame_defend_work);
	opensesame_defend_clear_ranges();
	pr_info("hooks_defend early observer stopped; early-marked requests require owner reload/reboot\n");
}

static int opensesame_defend_seen_get(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%u", READ_ONCE(opensesame_defend_seen));
}

static int opensesame_defend_blocked_get(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%ld",
			 atomic_long_read(&opensesame_defend_blocked));
}

static int opensesame_defend_session_get(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%ld",
		atomic_long_read(&opensesame_defend_session_blocked));
}

static int opensesame_read_bool(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%u", READ_ONCE(*(bool *)kp->arg));
}

static int opensesame_read_int(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%d", READ_ONCE(*(int *)kp->arg));
}

static int opensesame_read_ulong(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%lu",
		READ_ONCE(*(unsigned long *)kp->arg));
}

static int opensesame_defend_missed_get(char *buffer, const struct kernel_param *kp)
{
	return scnprintf(buffer, PAGE_SIZE, "%lu",
		READ_ONCE(opensesame_defend_kp.nmissed) +
		READ_ONCE(opensesame_defend_rp.nmissed));
}

static const struct kernel_param_ops opensesame_seen_ops = {
	.get = opensesame_defend_seen_get,
};
static const struct kernel_param_ops opensesame_blocked_ops = {
	.get = opensesame_defend_blocked_get,
};
static const struct kernel_param_ops opensesame_missed_ops = {
	.get = opensesame_defend_missed_get,
};

static const struct kernel_param_ops opensesame_session_ops = {
	.get = opensesame_defend_session_get,
};
static const struct kernel_param_ops opensesame_read_bool_ops = {
	.get = opensesame_read_bool,
};
static const struct kernel_param_ops opensesame_read_int_ops = {
	.get = opensesame_read_int,
};
static const struct kernel_param_ops opensesame_read_ulong_ops = {
	.get = opensesame_read_ulong,
};

module_param_cb(hooks_defend_watching,
	&opensesame_read_bool_ops, &opensesame_defend_watching, 0444);
MODULE_PARM_DESC(hooks_defend_watching, "Both observer probes are installed");
module_param_cb(hooks_defend_preexisting,
	&opensesame_read_int_ops, &opensesame_defend_preexisting, 0444);
MODULE_PARM_DESC(hooks_defend_preexisting, "Target existed at observer setup: 1 yes, 0 no, -1 unknown");
module_param_cb(hooks_defend_covered, &opensesame_read_bool_ops, &opensesame_defend_covered, 0444);
MODULE_PARM_DESC(hooks_defend_covered, "Observers were ready at the last target COMING event");
module_param_cb(hooks_defend_raced, &opensesame_read_bool_ops, &opensesame_defend_raced, 0444);
MODULE_PARM_DESC(hooks_defend_raced, "An incomplete target initialization window was observed this session");
module_param_cb(hooks_defend_error, &opensesame_read_int_ops, &opensesame_defend_error, 0444);
MODULE_PARM_DESC(hooks_defend_error, "Last observer setup error, 0 on success");
module_param_cb(hooks_defend_watch_ms,
	&opensesame_read_ulong_ops, &opensesame_defend_watch_ms, 0444);
module_param_cb(hooks_defend_coming_ms,
	&opensesame_read_ulong_ops, &opensesame_defend_coming_ms, 0444);
module_param_cb(hooks_defend_live_ms, &opensesame_read_ulong_ops, &opensesame_defend_live_ms, 0444);
module_param_cb(hooks_defend_going_ms,
	&opensesame_read_ulong_ops, &opensesame_defend_going_ms, 0444);
MODULE_PARM_DESC(hooks_defend_watch_ms, "Observer ready time in milliseconds since boot");
MODULE_PARM_DESC(hooks_defend_coming_ms, "Last target COMING time in milliseconds since boot");
MODULE_PARM_DESC(hooks_defend_live_ms, "Last target LIVE time in milliseconds since boot");
MODULE_PARM_DESC(hooks_defend_going_ms, "Last target GOING time in milliseconds since boot");
module_param_cb(hooks_defend_session_blocked, &opensesame_session_ops, NULL, 0444);
MODULE_PARM_DESC(hooks_defend_session_blocked, "Requests marked disabled in the current observer session");

module_param_cb(hooks_defend_seen, &opensesame_seen_ops, NULL, 0444);
MODULE_PARM_DESC(hooks_defend_seen, "Whether a target module event was observed in the current observer session");
module_param_cb(hooks_defend_blocked, &opensesame_blocked_ops, NULL, 0444);
MODULE_PARM_DESC(hooks_defend_blocked, "Registration requests marked disabled, not confirmed registrations");
module_param_cb(hooks_defend_missed, &opensesame_missed_ops, NULL, 0444);
MODULE_PARM_DESC(hooks_defend_missed, "Missed observer callbacks; nonzero means coverage is incomplete");

module_param_cb(hooks_defend_late_ready, &opensesame_read_bool_ops,
	&opensesame_late_ready, 0444);
module_param_cb(hooks_defend_late_error, &opensesame_read_int_ops,
	&opensesame_late_error, 0444);
module_param_cb(hooks_defend_late_disabled, &opensesame_read_ulong_ops,
	&opensesame_late_disabled, 0444);
module_param_cb(hooks_defend_late_candidates, &opensesame_read_ulong_ops,
	&opensesame_late_candidates, 0444);
module_param_cb(hooks_defend_late_symbols, &opensesame_read_ulong_ops,
	&opensesame_late_symbols, 0444);
module_param_cb(hooks_defend_late_targets, &opensesame_read_ulong_ops,
	&opensesame_late_targets, 0444);
module_param_cb(hooks_defend_late_scan_ms, &opensesame_read_ulong_ops,
	&opensesame_late_scan_ms, 0444);
module_param_cb(hooks_defend_late_restore_errors, &opensesame_read_ulong_ops,
	&opensesame_late_restore_errors, 0444);

static int opensesame_vermagic_ret_handler(struct kretprobe_instance *ri,
					   struct pt_regs *regs)
{
	regs->regs[0] = 1;
	return 0;
}
NOKPROBE_SYMBOL(opensesame_vermagic_ret_handler);

static int opensesame_crc_ret_handler(struct kretprobe_instance *ri,
				      struct pt_regs *regs)
{
	regs->regs[0] = 1;
	return 0;
}
NOKPROBE_SYMBOL(opensesame_crc_ret_handler);

static struct kretprobe opensesame_vermagic_rp = {
	.kp = { .symbol_name = "same_magic" },
	.handler = opensesame_vermagic_ret_handler,
	.maxactive = 32,
};
static struct kretprobe opensesame_crc_rp = {
	.kp = { .symbol_name = "check_version" },
	.handler = opensesame_crc_ret_handler,
	.maxactive = 32,
};

static int opensesame_apply_feature(bool *enabled, bool enable)
{
	bool crc = enabled == &opensesame_crc_enabled;
	struct kretprobe *rp = crc ? &opensesame_crc_rp : &opensesame_vermagic_rp;
	bool *registered = crc ? &opensesame_crc_registered :
				 &opensesame_vermagic_registered;
	const char *name = crc ? "CRC" : "vermagic";
	int ret;

	if (enabled == &opensesame_hooks_defend_enabled) {
		if (enable) {
			int late_ret;

			ret = opensesame_defend_start();
			late_ret = opensesame_late_start();
			/* Either path can work independently of the other. */
			return ret && late_ret ? ret : 0;
		}
		opensesame_defend_stop();
		opensesame_late_stop();
		return 0;
	}

	if (enable) {
		/* unregister leaves the resolved address; symbolic registration needs NULL. */
		rp->kp.addr = NULL;
		rp->kp.flags = 0;
		ret = register_kretprobe(rp);
		if (ret) {
			pr_err("%s unavailable (%d): check target symbol and kprobe support\n",
			       name, ret);
			return ret;
		}
		*registered = true;
		pr_info("%s bypass enabled\n", name);
	} else if (*registered) {
		unregister_kretprobe(rp);
		*registered = false;
		pr_info("%s bypass disabled\n", name);
	}
	return 0;
}

static int opensesame_set_feature(const char *val, const struct kernel_param *kp)
{
	bool *enabled = kp->arg;
	bool want;
	int ret;

	ret = kstrtobool(val, &want);
	if (ret)
		return ret;

	mutex_lock(&opensesame_lock);
	if (*enabled == want) {
		ret = 0;
		goto out;
	}
	if (!opensesame_initialized) {
		*enabled = want;
		ret = 0;
		goto out;
	}
	ret = opensesame_apply_feature(enabled, want);
	if (!ret)
		*enabled = want;
out:
	mutex_unlock(&opensesame_lock);
	return ret;
}

static const struct kernel_param_ops opensesame_bool_ops = {
	.set = opensesame_set_feature,
	.get = param_get_bool,
};

module_param_cb(vermagic, &opensesame_bool_ops, &opensesame_vermagic_enabled, 0644);
MODULE_PARM_DESC(vermagic, "Bypass same_magic() vermagic checks (default: 1)");
module_param_cb(crc, &opensesame_bool_ops, &opensesame_crc_enabled, 0644);
MODULE_PARM_DESC(crc, "Bypass check_version() symbol CRC checks (default: 1)");
module_param_cb(hooks_defend, &opensesame_bool_ops, &opensesame_hooks_defend_enabled, 0644);
MODULE_PARM_DESC(hooks_defend, "Early registration guard and post-load static loader-probe disable (default: 1)");

static int __init opensesame_init(void)
{
	bool *features[] = {
		&opensesame_hooks_defend_enabled,
		&opensesame_vermagic_enabled,
		&opensesame_crc_enabled,
	};
	const char *names[] = { "hooks_defend", "vermagic", "crc" };
	unsigned int i, requested = 0, active = 0;
	int ret, first_error = 0;

	if (!IS_ENABLED(CONFIG_ARM64))
		return -EINVAL;

	mutex_lock(&opensesame_lock);
	/* A missing optional symbol must not take down the working features. */
	for (i = 0; i < ARRAY_SIZE(features); i++) {
		if (!*features[i])
			continue;
		requested++;
		ret = opensesame_apply_feature(features[i], true);
		if (ret) {
			*features[i] = false;
			if (!first_error)
				first_error = ret;
			pr_warn("%s disabled after initialization error %d\n", names[i], ret);
		} else {
			active++;
		}
	}
	if (requested && !active) {
		mutex_unlock(&opensesame_lock);
		return first_error;
	}
	opensesame_initialized = true;
	mutex_unlock(&opensesame_lock);
	pr_info("loaded: vermagic=%u crc=%u hooks_defend=%u\n",
		opensesame_vermagic_enabled, opensesame_crc_enabled,
		opensesame_hooks_defend_enabled);
	return 0;
}

static void __exit opensesame_exit(void)
{
	mutex_lock(&opensesame_lock);
	opensesame_initialized = false;
	opensesame_defend_stop();
	opensesame_late_stop();
	opensesame_apply_feature(&opensesame_crc_enabled, false);
	opensesame_apply_feature(&opensesame_vermagic_enabled, false);
	mutex_unlock(&opensesame_lock);
	pr_info("unloaded: vermagic/CRC restored; late restoration attempted; early-disabled requests require owner reload/reboot\n");
}

module_init(opensesame_init);
module_exit(opensesame_exit);
MODULE_LICENSE("GPL");
MODULE_AUTHOR("ZRen277353");
MODULE_VERSION("0.5.0");
MODULE_DESCRIPTION("OpenSesame: vermagic, CRC and post-load hooks_defend probe controls");
