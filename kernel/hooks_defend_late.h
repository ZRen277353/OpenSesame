/* SPDX-License-Identifier: GPL-2.0 */
/* Included by opensesame.c: post-load handling of static vendor probes. */
#define OPENSESAME_LATE_MAX_PROBES 64
#define OPENSESAME_LATE_MAX_SYMBOLS 16384
#define OPENSESAME_LATE_MAX_OBJECT (64 * 1024)

typedef unsigned long (*opensesame_lookup_fn)(const char *name);
typedef int (*opensesame_probe_api_fn)(struct kprobe *kp);

static bool opensesame_late_enabled;
static bool opensesame_late_ready;
static int opensesame_late_error;
static unsigned long opensesame_late_disabled;
static unsigned long opensesame_late_candidates;
static unsigned long opensesame_late_symbols;
static unsigned long opensesame_late_targets;
static unsigned long opensesame_late_scan_ms;
static unsigned long opensesame_late_restore_errors;
static struct module *opensesame_late_owner;
struct opensesame_late_record {
	struct kprobe *kp;
	unsigned long address, pre, post, handler, entry;
	bool is_return;
};
static struct opensesame_late_record
	opensesame_late_saved[OPENSESAME_LATE_MAX_PROBES];
static opensesame_lookup_fn opensesame_late_lookup;
static opensesame_probe_api_fn opensesame_late_disable;
static opensesame_probe_api_fn opensesame_late_enable;

/* These functions are not guaranteed GKI exports. Resolve them at runtime,
 * preserve their real entry addresses, and keep indirect calls in typed nocfi
 * wrappers for Android kernels with the older Clang CFI implementation. */
static noinline __nocfi unsigned long opensesame_late_lookup_call(const char *name)
{
	return opensesame_late_lookup(name);
}
NOKPROBE_SYMBOL(opensesame_late_lookup_call);

static noinline __nocfi int opensesame_late_api_call(opensesame_probe_api_fn fn,
						   struct kprobe *kp)
{
	return fn(kp);
}
NOKPROBE_SYMBOL(opensesame_late_api_call);

static bool opensesame_late_in_range(unsigned long address, size_t bytes,
				    unsigned long base, unsigned long size)
{
	return base && address >= base && bytes <= size &&
	       address - base <= size - bytes;
}

static bool opensesame_late_contains(struct module *mod, unsigned long address,
				    size_t bytes, bool text)
{
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 4, 0)
	unsigned int i;

	for (i = 0; i < MOD_MEM_NUM_TYPES; i++) {
		if (mod_mem_type_is_init(i))
			continue;
		if (text && i != MOD_TEXT)
			continue;
		if (opensesame_late_in_range(address, bytes,
			(unsigned long)mod->mem[i].base, mod->mem[i].size))
			return true;
	}
#else
	if (opensesame_late_in_range(address, bytes,
		(unsigned long)mod->core_layout.base,
		text ? mod->core_layout.text_size : mod->core_layout.size))
		return true;
#ifdef CONFIG_ARCH_WANTS_MODULES_DATA_IN_VMALLOC
	if (!text && opensesame_late_in_range(address, bytes,
		(unsigned long)mod->data_layout.base, mod->data_layout.size))
		return true;
#endif
#endif
	return false;
}

static struct module *opensesame_late_get_owner(void)
{
	struct kset *set = THIS_MODULE->mkobj.kobj.kset;
	struct kobject *object;
	struct module *mod;

	if (!IS_ENABLED(CONFIG_SYSFS) || !set)
		return ERR_PTR(-EOPNOTSUPP);
	object = kset_find_obj(set, "hooks_defend");
	if (!object)
		return ERR_PTR(-ENOENT);
	/* mod_sysfs_teardown waits for the module kobject's references. Hold
	 * that reference until a LIVE module reference has been acquired. */
	mod = container_of(object, struct module_kobject, kobj)->mod;
	if (!mod || READ_ONCE(mod->state) != MODULE_STATE_LIVE)
		mod = ERR_PTR(-EAGAIN);
	else if (!try_module_get(mod))
		mod = ERR_PTR(-EAGAIN);
	kobject_put(object);
	return mod;
}

static const char * const opensesame_late_loader_names[] = {
	"load_module", "do_init_module", "may_init_module", "check_modinfo",
	"module_sig_check", "same_magic", "check_version",
	"security_kernel_read_file", "security_kernel_post_read_file",
	"security_kernel_load_data", "security_kernel_post_load_data",
	"__arm64_sys_init_module", "__arm64_sys_finit_module",
	"__do_sys_init_module", "__do_sys_finit_module",
};
static unsigned long
	opensesame_late_loader_addresses[ARRAY_SIZE(opensesame_late_loader_names)];

static bool opensesame_late_loader_address(unsigned long address)
{
	unsigned int i;

	if (!address)
		return false;
	for (i = 0; i < ARRAY_SIZE(opensesame_late_loader_addresses); i++)
		if (address == opensesame_late_loader_addresses[i])
			return true;
	return false;
}

static bool opensesame_late_owned_handler(struct module *mod,
					unsigned long first, unsigned long second)
{
	return opensesame_late_contains(mod, first, 1, true) ||
	       opensesame_late_contains(mod, second, 1, true);
}

static int opensesame_late_try_probe(struct module *mod, unsigned long address,
				   size_t available)
{
	struct kprobe snapshot, *kp = (struct kprobe *)address;
	struct kretprobe *rp = (struct kretprobe *)address;
	bool owned, is_return = false;
	unsigned long handler = 0, entry = 0;
	unsigned int i;
	int ret;

	if (available < sizeof(snapshot))
		return 0;
	memcpy(&snapshot, kp, sizeof(snapshot));
	if (!opensesame_late_loader_address((unsigned long)snapshot.addr) ||
	    (snapshot.flags & KPROBE_FLAG_GONE))
		return 0;
	owned = opensesame_late_owned_handler(mod,
		(unsigned long)snapshot.pre_handler,
		(unsigned long)snapshot.post_handler);
	if (!owned && available >= sizeof(*rp)) {
		handler = (unsigned long)READ_ONCE(rp->handler);
		entry = (unsigned long)READ_ONCE(rp->entry_handler);
		is_return = opensesame_late_owned_handler(mod, handler, entry);
		owned = is_return;
	}
	if (!owned)
		return 0;
	for (i = 0; i < opensesame_late_disabled; i++)
		if (opensesame_late_saved[i].kp == kp)
			return 0;
	WRITE_ONCE(opensesame_late_candidates, opensesame_late_candidates + 1);
	/* Preserve already-disabled probes: we must not enable them on exit. */
	if (snapshot.flags & KPROBE_FLAG_DISABLED)
		return 0;
	if (opensesame_late_disabled == ARRAY_SIZE(opensesame_late_saved))
		return -ENOSPC;
	/* The kernel validates object identity in the registered probe set
	 * under kprobe_mutex before changing anything. A matching byte pattern
	 * alone is never treated as a registered probe or written directly. */
	ret = opensesame_late_api_call(opensesame_late_disable, kp);
	if (ret == -EINVAL || ret == -ENOENT)
		return 0;
	if (ret)
		return ret;
	if (!(READ_ONCE(kp->flags) & KPROBE_FLAG_DISABLED))
		return -EACCES;
	opensesame_late_saved[opensesame_late_disabled] =
		(struct opensesame_late_record) {
			.kp = kp, .address = (unsigned long)snapshot.addr,
			.pre = (unsigned long)snapshot.pre_handler,
			.post = (unsigned long)snapshot.post_handler,
			.handler = handler, .entry = entry, .is_return = is_return,
		};
	WRITE_ONCE(opensesame_late_disabled, opensesame_late_disabled + 1);
	pr_info("hooks_defend: late disabled registered probe %ps -> %ps\n",
		kp, snapshot.addr);
	return 0;
}

static int opensesame_late_scan(struct module *mod)
{
#if IS_ENABLED(CONFIG_KALLSYMS)
	const struct mod_kallsyms *symbols = &mod->core_kallsyms;
	unsigned int i;
	int first_error = 0;

	if (!symbols->num_symtab ||
	    symbols->num_symtab > OPENSESAME_LATE_MAX_SYMBOLS ||
	    !opensesame_late_contains(mod, (unsigned long)symbols->symtab,
		(size_t)symbols->num_symtab * sizeof(Elf_Sym), false))
		return -ENODATA;
	for (i = 0; i < symbols->num_symtab; i++) {
		const Elf_Sym *symbol = &symbols->symtab[i];
		unsigned long start = kallsyms_symbol_value(symbol), offset;
		size_t size = symbol->st_size;

		if (ELF_ST_TYPE(symbol->st_info) != STT_OBJECT ||
		    size < sizeof(struct kprobe) || size > OPENSESAME_LATE_MAX_OBJECT ||
		    !IS_ALIGNED(start, sizeof(unsigned long)) ||
		    !opensesame_late_contains(mod, start, size, false))
			continue;
		WRITE_ONCE(opensesame_late_symbols, opensesame_late_symbols + 1);
		for (offset = 0; offset <= size - sizeof(struct kprobe);
		     offset += sizeof(unsigned long)) {
			int ret = opensesame_late_try_probe(mod, start + offset, size - offset);

			if (ret && !first_error)
				first_error = ret;
			if (ret == -ENOSPC)
				return ret;
		}
		cond_resched();
	}
	return first_error;
#else
	return -EOPNOTSUPP;
#endif
}

static void opensesame_late_worker(struct work_struct *work);
static DECLARE_DELAYED_WORK(opensesame_late_work, opensesame_late_worker);

static void opensesame_late_worker(struct work_struct *work)
{
	struct module *mod;
	int ret;

	if (!READ_ONCE(opensesame_late_enabled) || opensesame_late_owner)
		return;
	mod = opensesame_late_get_owner();
	if (IS_ERR(mod)) {
		ret = PTR_ERR(mod);
		if (ret == -ENOENT || ret == -EAGAIN) {
			if (READ_ONCE(opensesame_late_enabled))
				schedule_delayed_work(&opensesame_late_work, HZ);
		} else {
			WRITE_ONCE(opensesame_late_error, ret);
		}
		return;
	}
	ret = opensesame_late_scan(mod);
	WRITE_ONCE(opensesame_late_error, ret);
	WRITE_ONCE(opensesame_late_scan_ms, opensesame_boot_ms());
	WRITE_ONCE(opensesame_late_ready, true);
	/* Only statically allocated, validated objects are retained, with a
	 * module reference preventing their owner from being unloaded. */
	if (opensesame_late_disabled)
		opensesame_late_owner = mod;
	else
		module_put(mod);
	pr_info("hooks_defend: late scan ready: targets=%lu objects=%lu candidates=%lu disabled=%lu error=%d\n",
		opensesame_late_targets, opensesame_late_symbols,
		opensesame_late_candidates, opensesame_late_disabled, ret);
}

static int opensesame_late_start(void)
{
	struct kprobe resolver = {
		.symbol_name = "kallsyms_lookup_name",
		.flags = KPROBE_FLAG_DISABLED,
	};
	unsigned int i;
	int ret;

	WRITE_ONCE(opensesame_late_ready, false);
	WRITE_ONCE(opensesame_late_error, 0);
	WRITE_ONCE(opensesame_late_candidates, 0);
	WRITE_ONCE(opensesame_late_symbols, 0);
	WRITE_ONCE(opensesame_late_targets, 0);
	WRITE_ONCE(opensesame_late_scan_ms, 0);
	WRITE_ONCE(opensesame_late_restore_errors, 0);
	ret = register_kprobe(&resolver);
	if (ret)
		goto error;
	opensesame_late_lookup = (opensesame_lookup_fn)resolver.addr;
	unregister_kprobe(&resolver);
	opensesame_late_disable = (opensesame_probe_api_fn)
		opensesame_late_lookup_call("disable_kprobe");
	opensesame_late_enable = (opensesame_probe_api_fn)
		opensesame_late_lookup_call("enable_kprobe");
	if (!opensesame_late_disable || !opensesame_late_enable) {
		ret = -EOPNOTSUPP;
		goto error;
	}
	for (i = 0; i < ARRAY_SIZE(opensesame_late_loader_names); i++) {
		opensesame_late_loader_addresses[i] =
			opensesame_late_lookup_call(opensesame_late_loader_names[i]);
		if (opensesame_late_loader_addresses[i])
			opensesame_late_targets++;
	}
	if (!opensesame_late_targets) {
		ret = -ENOENT;
		goto error;
	}
	WRITE_ONCE(opensesame_late_enabled, true);
	schedule_delayed_work(&opensesame_late_work, 0);
	return 0;
error:
	WRITE_ONCE(opensesame_late_error, ret);
	pr_warn("hooks_defend: late setup unavailable (%d)\n", ret);
	return ret;
}

static void opensesame_late_stop(void)
{
	unsigned int i;

	WRITE_ONCE(opensesame_late_enabled, false);
	cancel_delayed_work_sync(&opensesame_late_work);
	for (i = 0; i < opensesame_late_disabled; i++) {
		struct opensesame_late_record *saved = &opensesame_late_saved[i];
		struct kprobe *kp = saved->kp;
		struct kretprobe *rp = (struct kretprobe *)kp;
		int ret = -ESTALE;

		/* Do not enable a static object that its owner has repurposed. */
		if ((unsigned long)READ_ONCE(kp->addr) == saved->address &&
		    (unsigned long)READ_ONCE(kp->pre_handler) == saved->pre &&
		    (unsigned long)READ_ONCE(kp->post_handler) == saved->post &&
		    (!saved->is_return ||
		     ((unsigned long)READ_ONCE(rp->handler) == saved->handler &&
		      (unsigned long)READ_ONCE(rp->entry_handler) == saved->entry))) {
			if (READ_ONCE(kp->flags) & KPROBE_FLAG_DISABLED)
				ret = opensesame_late_api_call(opensesame_late_enable, kp);
			else
				ret = 0;
		}
		if (ret) {
			opensesame_late_restore_errors++;
			pr_warn("hooks_defend: late probe restoration failed (%d)\n", ret);
		}
		memset(saved, 0, sizeof(*saved));
	}
	WRITE_ONCE(opensesame_late_disabled, 0);
	if (opensesame_late_owner) {
		module_put(opensesame_late_owner);
		opensesame_late_owner = NULL;
	}
}
