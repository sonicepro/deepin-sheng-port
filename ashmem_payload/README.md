# ashmem_payload — real `/dev/ashmem` for sheng (sm8550)

Fixes the kmre WebView crash **"click some pages → freeze → jumps back a page"**.

## Why

The sm8550 mainline kernel (`7.2.6-sm8550`, ianchb/sm8550-mainline) has **no
ashmem driver** — no `/dev/ashmem`, no `CONFIG_ASHMEM`. Android therefore falls
back to `sys.use_memfd=true`: ashmem is *emulated over memfd*. On this kernel
memfd seals are broken (`memfd_create` returns an fd that already has
`F_SEAL_SEAL`; `F_ADD_SEALS(F_SEAL_FUTURE_WRITE)` → `EPERM`), so a **read-only
ashmem region cannot be created**. Chromium's `PlatformSharedMemoryRegion::Take()`
re-checks the region's protection mask and aborts on mismatch
(`base/memory/platform_shared_memory_region_android.cc:189`,
`LOG(ERROR) << "Ashmem region has a wrong protection mask..."` → the caller's
`CHECK()` fails → `ImmediateCrash()` = `tgkill(SIGTRAP)`).

That kills the WebView **sandboxed renderer process**, so any app page that
transfers a read-only shared-memory region crashes and reloads — exactly the
"freeze then back to previous page" symptom.

## Fix

1. **Kernel**: ship `ashmem_linux.ko` (this directory) → creates a real
   `/dev/ashmem` misc device with correct protection-mask semantics. Android's
   `ueventd` rule `/dev/ashmem* 0666` (already in the kmre image) creates the node
   in the container automatically.
2. **Container**: force `sys.use_memfd=false` so Android's `libcutils` uses
   `/dev/ashmem` instead of memfd. kmre writes `sys.use_memfd=true` into
   `/data/local.prop`; we uncomment `setprop sys.use_memfd false` in the kmre
   image's `system/etc/init/hw/init.rc` (runs after local.prop, before zygote → wins).

## The .ko

`ashmem_linux.ko` — built from openKylin's `linux-source-7.0.0`
`drivers/staging/android/ashmem.c` (very close API to 7.2.6). Two changes:

* `MODULE_LICENSE("GPL")` / `MODULE_DESCRIPTION` — the upstream copy is builtin,
  so it lacks these module macros.
* **kprobe** — `shmem_zero_setup()` is **not** `EXPORT_SYMBOL()`'d in this
  kernel, so a loadable module cannot resolve it at load time. `ashmem` resolves
  its runtime address (KASLR-safe) via `register_kprobe()` in `ashmem_init()`
  and calls it through a function pointer. `CONFIG_KPROBES=y` and
  `register_kprobe` are `EXPORT_SYMBOL_GPL`, so this works.

vermagic: `7.2.6-sm8550-00102-gef2f794ee6f0 SMP preempt mod_unload aarch64`
(== `uname -r`). ⚠️ Rebuild if the injected kernel version changes.

## Rebuild

```sh
# on the device, as root; needs the kernel source tree (default /root/sm8550)
tools/sheng-ashmem-build.sh /root/sm8550     # → ashmem_payload/ashmem_linux.ko
```

## Verify

```sh
modprobe ashmem_linux && grep ashmem /proc/misc && ls -la /dev/ashmem
# then, in the kmre container:
docker exec kmre-1000-luser getprop sys.use_memfd   # → false
docker exec kmre-1000-luser grep -c /dev/ashmem /proc/$(docker exec kmre-1000-luser pidof <app>)/maps
```
