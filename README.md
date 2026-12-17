# Midori-Cashiris-Zumapro

Custom Linux `6.1.194` kernel for **Pixel 9 Pro XL (`komodo` / `zumapro`, Tensor G4)** targeting Stock Android 17 `CP4A` (`ro.boot.veritymode=enforcing` via `CONFIG_INTEGRATE_MODULES=y`).

## Base & Fixes
- **Base:** `Trijal08/anaconda_kernel_google_tensynos` (`anaconda-tensynos-los24.0` @ `492b7cd`, Linux `6.1.194`, `bcmdhd4390` `103.511.77.27`, `CONFIG_ZCOMP_EH=m`, `CONFIG_ZRAM_GS=m`, `CONFIG_INTEGRATE_MODULES=y`, `CONFIG_LTO_CLANG_THIN=y`, `CONFIG_SCHED_CASS=y`)
- **Stock A17 CP4A Fixes (ported from `Ante0/android_kernel_google_tensynos`):**
  - Removed `ANDROID_SIMPLE_LMK` and restored `CONFIG_PSI=y`, `CONFIG_MEMCG=y`, `CONFIG_MEMCG_KMEM=y`, and `mm/vmscan.c` (`kshrinkd` / `shrinker_list`) compatibility
  - Removed `cgroup_disable=pressure` and switched `kvm-arm.mode=protected` in `CONFIG_CMDLINE`
  - Reverted `vh_do_sync_mmap_readahead` in `google-modules/soc/gs/drivers/soc/google/vh/`
- **Midori Fixes:** `unicode_bypass_fix_6.1++`, ALSA `snd_pcm_drain`/`wait_for_avail` `wait_time` fix, `tcp_plb.c` `get_random_u32_below(pause)` guard (CVE-2026-43499/64560/98260 & `libbpf.c` already present in `6.1.194`).

## Features
- **Root & Hiding:** `MidoriSU-XX` (de-inlined SUSFS, `com.midori.supermanager`), automated `SUSFS` sync + de-inlining (`.github/workflows/sync-susfs.yml`, `.github/scripts/sync_susfs_patches.py`, `.github/scripts/susfs_deinlined.sh`), `VPNHide Next` (`soranerai/vpnhide_next_backend`), `NoMount`, `fgetpriority`
- **Schedulers & Networking:** `Hardened BORE 5.1.0`, `ADIOS v4` (`CONFIG_MQ_IOSCHED_DEFAULT_ADIOS=y`), native `BBRv3` (`CONFIG_DEFAULT_BBR=y` + `FQ`/`CAKE`/`ZSTD`)
- **Drivers & FS:** `NTSYNC`, `NTFS`/`NTFS3`, `WrapFD`, `v4l2loopback`

## Build
Triggered via GitHub Actions (`.github/workflows/build.yml`) using Clang `r536225`, producing an AnyKernel3 `Image.lz4` + `dtb` (`boot` + `vendor_kernel_boot`) flashable zip for `komodo`/`zumapro`.
