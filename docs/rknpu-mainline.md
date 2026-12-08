# Vendor RKNPU driver on mainline kernels

The `ggml-rknpu2` backend uses Rockchip's vendor RKNN runtime (`librknnrt`), which talks to the
out-of-tree `rknpu` kernel driver. Rockchip only ships that driver in its BSP kernels (5.10, 6.1).
Mainline kernels 6.18+ instead ship the in-tree `rocket` driver, a different stack that cannot run
RKNN or this backend.

This page describes how to install the vendor `rknpu` driver on a mainline kernel with
[antonioacg/rknpu-rk3588](https://github.com/antonioacg/rknpu-rk3588), so the backend can use the NPU.

## The two NPU stacks

| Stack | Driver | Userspace | Models | Works with this backend |
| --- | --- | --- | --- | --- |
| Vendor RKNN | `rknpu` (out-of-tree, DKMS) | librknnrt 2.x | `.rknn`, matmul | yes |
| Mainline Rocket | `accel/rocket` (in-tree) | Mesa Teflon / TFLite | `.tflite` | no |

The two are mutually exclusive on the same NPU nodes. The setup below converts the device tree to the
vendor node and keeps the in-tree `rocket` module from binding.

## Tested

| Board | Kernel | Status |
| --- | --- | --- |
| FriendlyElec NanoPi R6S (RK3588S), DietPi / Debian 13 | `6.18.60-current-rockchip64` | validated 2026-12-08 |
| Orange Pi 5 Pro (RK3588S), Armbian | `6.18.22-current-rockchip64` | upstream project |

Exact tested pins: driver 0.9.8 (`rknpu` DKMS), `librknnrt` 2.3.2 (vendored in this repo),
rknpu-rk3588 `deaea9e0b935992391a9c7ddfff7725973d353c2`, driver submodule
`ref/rknpu-module` `14663116c182e095abde4cc278b8c86a64839a5f`.

On the R6S the vendor driver exposes the NPU as `renderD128` and panthor moves to `renderD129`. The
numbering is not stable across boots, so always map the whole `/dev/dri`.

## Quick start

Run on the board:

```sh
sudo ./scripts/rknpu-mainline-setup.sh --install-deps --install-hook
sudo reboot
sudo ./scripts/rknpu-mainline-setup.sh --verify
```

The script:

- detects the board DTB from `/boot/dietpiEnv.txt` or `/boot/armbianEnv.txt` (`fdtfile`);
- clones `antonioacg/rknpu-rk3588` at the pinned commit and the `ref/rknpu-module` submodule;
- merges the overlay offline into the board DTB and saves `<dtb>.bak`;
- installs the DKMS module;
- writes `/etc/modules-load.d/rknpu.conf` and `/etc/modprobe.d/blacklist-rocket.conf`;
- rebuilds the initramfs.

`--install-hook` adds `/etc/kernel/postinst.d/zz-rknpu-overlay` so the overlay is re-applied after a
kernel upgrade.

## Manual install

If you prefer to run the upstream steps yourself:

```sh
sudo apt install dkms patch device-tree-compiler cpp linux-headers-$(uname -r)

git clone https://github.com/antonioacg/rknpu-rk3588.git
cd rknpu-rk3588
git checkout deaea9e0b935992391a9c7ddfff7725973d353c2
git submodule update --init ref/rknpu-module

# board-specific DTB (this example is the NanoPi R6S)
sudo DTB_TARGET=/boot/dtb/rockchip/rk3588s-nanopi-r6s.dtb ./scripts/apply-overlay.sh
sudo ./scripts/install-dkms.sh

echo rknpu | sudo tee /etc/modules-load.d/rknpu.conf
echo 'blacklist rocket' | sudo tee /etc/modprobe.d/blacklist-rocket.conf
sudo update-initramfs -u
sudo reboot
```

The overlay must be merged offline with `fdtoverlay` and `fdtput -r`. U-Boot `fdt apply` (and DietPi
`user_overlays`) cannot delete the sibling NPU/IOMMU nodes, so do not use those for this.

## Verify

```sh
sudo ./scripts/rknpu-mainline-setup.sh --verify
```

Expected on the R6S:

```text
[rknpu] kernel: 6.18.60-current-rockchip64
[rknpu] module version: 0.9.8
[rknpu] driver version: RKNPU driver: v0.9.8
[rknpu] vendor render node: /sys/class/drm/renderD128
[rknpu] npu devfreq: /sys/class/devfreq/fdab0000.npu
[rknpu] rocket is not bound to the NPU
[rknpu] verification passed
```

Manual checks:

```sh
cat /sys/module/rknpu/version                  # 0.9.8
sudo cat /sys/kernel/debug/rknpu/version       # RKNPU driver: v0.9.8
ls -l /dev/dri                                 # vendor node and GPU node
grep -i rknpu /sys/class/drm/renderD*/device/uevent
ls -d /sys/class/devfreq/*npu*                 # /sys/class/devfreq/fdab0000.npu
sudo dmesg | grep -iE 'rknpu|rocket'
```

The driver logs `using non-iommu mode` and starts at 200 MHz / 800 mV. The OPP table allows
300 MHz to 1 GHz.

<details>
<summary>Validated R6S output</summary>

```text
[    2.634129] rknpu: loading out-of-tree module taints kernel.
[    2.635599] RKNPU fdab0000.npu: RKNPU: rknpu iommu device-tree entry not found!, using non-iommu mode
[    2.637415] [drm] Initialized rknpu 0.9.8 for fdab0000.npu on minor 1
[    2.640224] RKNPU fdab0000.npu: RKNPU: devfreq enabled, initial freq: 200000000 Hz, volt: 800000 uV

/sys/class/devfreq/fdab0000.npu
cur_freq: 200000000
available: 300000000 400000000 500000000 600000000 700000000 800000000 900000000 1000000000
```

</details>

## Build and run

```sh
ulimit -n 65536
cmake -B build -DLLAMA_RKNPU2=ON -DCMAKE_BUILD_TYPE=Release
cmake --build build -j$(nproc)

echo performance | sudo tee /sys/class/devfreq/*npu*/governor
./build/bin/llama-bench -m model-Q8_0.gguf -t 4
```

Keep one NPU consumer per boot (`-np 1` with `llama-server`). For containers, map the whole `/dev/dri`
and `/dev/dma_heap`; render node numbering is not stable. On the R6S the vendor NPU was `renderD128`
and panthor was `renderD129`, but do not hardcode either.

`librknnrt` finds the vendor node automatically. `RKNPU_DEVICE` defaults to `RK3588`; set
`RKNPU_HYBRID` to choose pipelines (for example `W8A8_STANDARD`).

## Board notes

- **NanoPi R6S**: DTB is `/boot/dtb/rockchip/rk3588s-nanopi-r6s.dtb`. NPU supply is `vdd_npu_s0`
  (rk8602 at `i2c@feaa0000`), max 950 mV. All OPP targets are at or below 850 mV.
- **Render node numbering**: after the vendor driver loads, the NPU was `renderD128` and panthor moved
  to `renderD129` on the R6S. Treat both as dynamic.
- **Reset IDs differ between kernel versions.** The overlay compiles symbolic constants from the
  installed `linux-headers-$(uname -r)`, so always build against the running kernel's headers. Do not
  copy numeric reset IDs from documentation.
- The upstream overlay currently runs the NPU without IOMMU (it removes the IOMMU nodes). This is the
  validated mode; the driver logs `using non-iommu mode` and `RKNPU_DOMAINS` may be unavailable.
- The vendor devfreq node is `/sys/class/devfreq/fdab0000.npu`; it starts at 200 MHz / 800 mV and the
  OPP table allows 300 MHz to 1 GHz.
- The overlay deletes NPU cores 1 and 2 and re-exposes all three cores through the combined
  `/npu@fdab0000` node, as the vendor driver expects.

## Kernel upgrades

A kernel upgrade replaces `/boot/dtb-<version>/`, so the merged DTB is lost. Either:

- rerun `sudo ./scripts/rknpu-mainline-setup.sh` after each upgrade, or
- install the hook with `--install-hook` (writes `/etc/kernel/postinst.d/zz-rknpu-overlay`).

DKMS rebuilds the module automatically when matching headers are installed. After a kernel upgrade
run `--verify`; if the vendor render node is missing, rerun the setup (the postinst hook can run
before the new DTB package is unpacked).

## Troubleshooting

| Symptom | Cause | Fix |
| --- | --- | --- |
| `rknn_matmul_create` fails | vendor driver missing | check `/dev/dri`, `dmesg`, run `--verify` |
| `rocket` still bound | overlay not applied | re-run setup, reboot |
| module build fails | headers missing or API drift | install `linux-headers-$(uname -r)`, check `dmesg`/DKMS log |
| no vendor render node | `rocket` not blacklisted or overlay missing | blacklist, reboot, `--verify` |
| overlay lost after upgrade | new DTB tree | re-run setup or use `--install-hook` |
| `DTB already has the vendor node but .bak is missing` | DTB merged manually | restore the original DTB, then rerun |
| `dkms: command not found` | `/usr/sbin` is not in `PATH` | use `sudo dkms` or `/usr/sbin/dkms` |
| `sudo cat /sys/kernel/debug/rknpu/version` is empty | debugfs is root-only | run the command with `sudo` |
| vendor node is `renderD128`, GPU is `renderD129` | render minors are allocated dynamically | map the whole `/dev/dri`; do not hardcode |
| patch fails after overriding `--ref` | newer upstream submodule | use the pinned default commit |

## Rollback

```sh
sudo rm -f /etc/modprobe.d/blacklist-rocket.conf /etc/modules-load.d/rknpu.conf
sudo cp /boot/dtb/rockchip/rk3588s-nanopi-r6s.dtb.bak \
        /boot/dtb/rockchip/rk3588s-nanopi-r6s.dtb
sudo dkms remove rknpu/0.9.8 --all
sudo update-initramfs -u
sudo reboot
```

## Licensing

`rknpu-rk3588` and the `rknpu` kernel driver are GPL-2.0. This repository is MIT. The setup script
clones the kernel-side project at install time; it does not vendor GPL code into this tree.
