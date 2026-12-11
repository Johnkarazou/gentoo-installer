# gentoo-installer

Unattended Gentoo installer. Boot the official Gentoo minimal ISO, answer a few questions, come back about a day later to:

```
Gentoo installation is done, please reboot!
```

```bash
curl -LO https://raw.githubusercontent.com/Johnkarazou/gentoo-installer/main/gentoo-install.sh
bash gentoo-install.sh
```

No network yet? The script starts DHCP on wired interfaces by itself. For Wi-Fi run `net-setup` first.

## What you get

- KDE Plasma (Wayland) on OpenRC, `~amd64`, SDDM, NetworkManager, PipeWire, CUPS, Bluetooth
- Everything compiled for **your** CPU: `-march=native -O3 -flto -fgraphite-identity -floop-nest-optimize`, `RUSTFLAGS=-C target-cpu=native`
- GCC rebuilt first with `lto graphite`, then the whole stage3 rebuilt with the hardcore flags
- `gentoo-kernel` built with `CONFIG_X86_NATIVE_CPU=y` (kernel `-march=native`), generic dracut initramfs, GRUB, Plymouth
- zram swap and a swap file, the sysctl tuning, zsh with autosuggestions and syntax highlighting, the full tool and app list
- Optional Android build tools (adb, repo, kotlin, soong tmp dir)

## Hardware detection (works on any x86-64 PC)

| Detected | Result |
|---|---|
| UEFI or legacy BIOS | GPT + ESP + GRUB EFI (plus the removable fallback path), or GPT + BIOS boot + GRUB pc |
| CPU | `-march=native`, `CPU_FLAGS_X86` from `cpuid2cpuflags`, Intel microcode (AMD microcode comes with linux-firmware) |
| Intel / AMD / NVIDIA GPU, hybrids | `VIDEO_CARDS` built from what is present |
| NVIDIA generation | Turing+ uses the current driver; Blackwell uses the open kernel module; Maxwell/Pascal/Volta are pinned to the 580 branch; Kepler and older use nouveau |
| Virtual machine | virgl / vmware drivers |
| RAM and threads | `MAKEOPTS`, parallel packages, fewer jobs for the biggest C++ builds; swap sized from RAM |
| Intel Wi-Fi, laptop | iwlwifi options, power profiles |
| Disk naming | sda / nvme0n1p1 / mmcblk… read from the real partition table |

## When something breaks

- **A package fails with the hardcore flags:** it is rebuilt without LTO, then with `-O2`. The tier that worked is written to `/etc/portage/package.env/zz-gentoo-autoinstall` for **that version only**: the next version is tried hardcore again.
- **A build runs out of memory:** it is retried with one job.
- **A package fails at every tier:** it is skipped and listed in the final report. A package the system needs (kernel, GRUB, Plasma, SDDM…) stops the install with a clear message instead.
- **Power cut, Ctrl+C or a stop:** boot the ISO and run the same command again. It finds the unfinished install and resumes. Nothing is erased.
- **Watch it:** it runs in tmux (`tmux attach -t gentoo-install`). The second window shows the live log. Run `bash gentoo-install.sh --status` from another console.

Logs and the report live in `/var/lib/gentoo-autoinstall/` on the new system.

## Updating later: `gentoo-update`

The installed system has a `gentoo-update` command: sync + `emerge -uDN @world` with the same automatic fallback.
A lighter tier belongs to **one version only** (`~cat/pkg-VERSION` in `package.env`). When a new version of
that package arrives, it is built with the hardcore flags again, and falls back again only if it fails again.

## Proof: which flags every package really got

`gentoo-install.sh --flags-report [--root DIR] [--html FILE]` (also run at the end of the install and after every
`gentoo-update`) reads portage's own build record of every installed package (`/var/db/pkg/*/*/environment.bz2`,
the environment the build actually ran with, after any filtering by the Gentoo ebuild). It counts only packages
that installed machine code and splits them into:

- fully hardcore (`-march=native -O3 -flto` + graphite)
- hardcore, but the Gentoo ebuild itself removed a flag (upstream knows it breaks), with the flag shown
- installer fallbacks (no LTO / `-O2`)
- GCC (its build ignores user flags on purpose)
- anything built before the hardcore switch

It also gives the share of each flag. The HTML page lists the exact CFLAGS of every package that is not fully hardcore.

## Unattended answers

`bash gentoo-install.sh --answers answers.conf` (see `answers.example`). Password fields are SHA-512 crypt hashes (`openssl passwd -6`), never clear text.

## Testing

`tests/qemu-test.sh` boots the official ISO in QEMU/KVM (UEFI, NVMe, virtio GPU) and boots the installed disk afterwards.
`bash gentoo-install.sh --validate` inside a stage3 container resolves every package set against the current tree in about a minute.
