#!/usr/bin/env bash
# desc: Unattended Gentoo installer: answer the questions once, come back when it says "done, please reboot".
#
# Gentoo Zen Installer v2
#
# Boot the official Gentoo minimal ISO, then:
#   curl -LO https://raw.githubusercontent.com/Johnkarazou/gentoo-installer/main/gentoo-install.sh
#   bash gentoo-install.sh
#
# What it does (in this order, same path as the hand-written guide):
#   live ISO : questions -> hardware detection -> partition/format -> swap -> stage3 (signature checked)
#   chroot   : sync -> profile -> safe flags -> GCC (lto+graphite) -> hardcore flags -> toolchain bits
#              -> git sync -> glibc/libxcrypt -> full @world rebuild with hardcore flags -> dev tools
#              -> kernel (gentoo-kernel, -march=native) + GRUB -> system config -> desktop of your choice
#                 (KDE Plasma, GNOME, XFCE, MATE or labwc) -> package groups -> zram/sysctl -> user -> ccache
#              -> login screen -> optional theme -> services -> cleanup
#   live ISO : fstab -> unmount -> "Gentoo installation is done, please reboot!"
#
# Every step is checkpointed on the target disk: if anything stops it (power cut, Ctrl+C, a failure it
# could not recover from), boot the ISO again and re-run the same command: it resumes where it stopped.
#
# Builds use the hardcore flags (-march=native -O3 -flto -fgraphite). A package that fails with them is
# rebuilt automatically with a lighter tier (no LTO, then -O2); the tier that worked is recorded in
# /etc/portage/package.env for that version only: the next version is tried hardcore again.
#
# Options:
#   --answers FILE   take the answers from FILE (KEY=VALUE, see answers.example) instead of asking
#   --status         show progress of a running/stopped installation
#   --update         (installed system, also as 'gentoo-update') sync + update @world with the same automatic
#                    flag fallback; a new version of a package that needed a lighter tier is tried hardcore again
#   --flags-report [--root DIR] [--html FILE]   proof of the flags every installed package was really built with
#   --themes         (installed system) install / refresh the chosen theme now (gentoo-update does it too)
#   --no-tmux        do not wrap the run in a tmux session
#   --chroot         (internal) second half, runs inside the new system
#   --validate       (development) check configs + resolve every package set inside a Gentoo container

set -uo pipefail

GI_VERSION="2.0.0"
GI_SELF="$(readlink -f "${BASH_SOURCE[0]}")"
# how to re-run me: the official minimal ISO logs in as root, the LiveGUI ISO as user "gentoo" (needs sudo)
GI_SUDO=""; { [ -n "${SUDO_USER:-}" ] && [ "${SUDO_USER}" != root ]; } || [ "$EUID" -ne 0 ] && GI_SUDO="sudo "
GI_TARGET="/mnt/gentoo"
GI_DIR="/var/lib/gentoo-autoinstall"          # inside the new system
DESKTOPS=(plasma gnome xfce mate labwc)
profile_for() {     # Gentoo profile per desktop: Plasma and GNOME have their own, the others use plain desktop
    case "$1" in
        plasma) echo default/linux/amd64/23.0/desktop/plasma ;;
        gnome)  echo default/linux/amd64/23.0/desktop/gnome ;;
        *)      echo default/linux/amd64/23.0/desktop ;;
    esac
}
desktop_desc() {
    case "$1" in
        plasma) echo "KDE Plasma - full featured, heaviest (Wayland, SDDM)" ;;
        gnome)  echo "GNOME      - modern and simple, no KDE at all (Wayland, GDM)" ;;
        xfce)   echo "XFCE       - light and very customizable (X11, LightDM)" ;;
        mate)   echo "MATE       - light and classic (X11, LightDM)" ;;
        labwc)  echo "labwc      - lightest: Wayland window manager + panel, preconfigured (greetd)" ;;
    esac
}
GI_STAGE3_FLAVOR="desktop-openrc"
GI_AUTOBUILDS="https://distfiles.gentoo.org/releases/amd64/autobuilds"
GI_MIN_DISK_GB=60

# ---------------------------------------------------------------------------------------------
# UI helpers
# ---------------------------------------------------------------------------------------------
c_red=$'\e[1;31m'; c_grn=$'\e[1;32m'; c_yel=$'\e[1;33m'; c_blu=$'\e[1;34m'; c_mag=$'\e[1;35m'; c_off=$'\e[0m'
ts()    { date '+%H:%M:%S'; }
info()  { printf '%s[%s] %s%s\n' "$c_blu" "$(ts)" "$*" "$c_off"; logline "INFO $*"; }
ok()    { printf '%s[%s] OK  %s%s\n' "$c_grn" "$(ts)" "$*" "$c_off"; logline "OK   $*"; }
warn()  { printf '%s[%s] !!  %s%s\n' "$c_yel" "$(ts)" "$*" "$c_off" >&2; logline "WARN $*"; }
err()   { printf '%s[%s] ERR %s%s\n' "$c_red" "$(ts)" "$*" "$c_off" >&2; logline "ERR  $*"; }
header(){ printf '\n%s==== %s ====%s\n' "$c_mag" "$*" "$c_off"; logline "==== $*"; }
src_profile() { set +u; source /etc/profile >/dev/null 2>&1; set -u; }
logline(){ [ -n "${GI_MAINLOG:-}" ] && [ -d "$(dirname "$GI_MAINLOG")" ] && printf '%s %s\n' "$(date '+%F %T')" "$*" >> "$GI_MAINLOG" 2>/dev/null; return 0; }

die() {
    err "$*"
    printf '\n%s' "$c_red"
    printf '  The installation stopped. Nothing is lost: every finished step is saved.\n'
    printf '  Logs: %s\n' "${GI_LOGROOT:-$GI_DIR/logs}"
    printf '  Fix the cause (or just retry if it was the network) and run the same command again:\n'
    printf '      %sbash %s\n' "$GI_SUDO" "${GI_ORIG_SELF:-$GI_SELF}"
    printf '%s\n' "$c_off"
    exit 1
}

ask() {         # ask VAR "Question" "default"
    local __var="$1" __q="$2" __def="${3:-}" __ans
    while :; do
        if [ -n "$__def" ]; then read -r -p "$__q [$__def]: " __ans </dev/tty; else read -r -p "$__q: " __ans </dev/tty; fi
        __ans="${__ans:-$__def}"
        [ -n "$__ans" ] && break
    done
    printf -v "$__var" '%s' "$__ans"
}
ask_yn() {      # ask_yn "Question" y|n  -> returns 0 for yes
    local q="$1" def="$2" a
    read -r -p "$q [$( [ "$def" = y ] && echo Y/n || echo y/N )]: " a </dev/tty
    a="${a:-$def}"; [[ "$a" =~ ^[Yy] ]]
}
ask_pw() {      # ask_pw VAR "for whom" -> VAR gets SHA-512 crypt hash, never the clear text
    local __var="$1" who="$2" p1 p2
    while :; do
        read -r -s -p "Password for $who: " p1 </dev/tty; echo
        read -r -s -p "Repeat password for $who: " p2 </dev/tty; echo
        [ -z "$p1" ] && { warn "Empty password, try again."; continue; }
        [ "$p1" = "$p2" ] && break
        warn "Passwords do not match, try again."
    done
    printf -v "$__var" '%s' "$(printf '%s' "$p1" | openssl passwd -6 -stdin)"
}

# ---------------------------------------------------------------------------------------------
# State (checkpoints) - stored on the target disk
# ---------------------------------------------------------------------------------------------
state_file() { echo "${GI_ROOTPFX}${GI_DIR}/state"; }
done_step()  { grep -qx "$1" "$(state_file)" 2>/dev/null; }
mark_step()  { echo "$1" >> "$(state_file)"; ok "step '$1' finished"; }
run_step() {    # run_step name function [args]
    local name="$1"; shift
    if done_step "$name"; then return 0; fi
    header "$name"
    local t0=$SECONDS
    "$@" || die "step '$name' failed"
    mark_step "$name"
    logline "TIME $name $((SECONDS - t0))s"
}

save_kv() {     # save_kv file VAR...
    local f="$1"; shift; local v
    : > "$f"; chmod 600 "$f"
    for v in "$@"; do printf '%s=%q\n' "$v" "${!v-}" >> "$f"; done
}

# ---------------------------------------------------------------------------------------------
# Hardware detection (runs on the live ISO, result saved to hw.conf)
# ---------------------------------------------------------------------------------------------
detect_hw() {
    HW_FIRMWARE=bios; [ -d /sys/firmware/efi ] && HW_FIRMWARE=uefi
    HW_NPROC=$(nproc)
    HW_RAM_GB=$(( ($(awk '/^MemTotal/{print $2}' /proc/meminfo) + 524288) / 1048576 ))
    HW_CPU_VENDOR=other
    grep -q GenuineIntel /proc/cpuinfo && HW_CPU_VENDOR=intel
    grep -q AuthenticAMD /proc/cpuinfo && HW_CPU_VENDOR=amd
    HW_CPU_MODEL="$(awk -F': ' '/^model name/{print $2; exit}' /proc/cpuinfo)"

    local dmi; dmi="$(cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name 2>/dev/null | tr '\n' ' ')"
    HW_VIRT=none
    case "$dmi" in
        *QEMU*|*KVM*|*"Standard PC"*) HW_VIRT=kvm ;;
        *VMware*)                      HW_VIRT=vmware ;;
        *innotek*|*VirtualBox*)        HW_VIRT=virtualbox ;;
        *Microsoft*Virtual*)           HW_VIRT=hyperv ;;
    esac
    [ "$HW_VIRT" = none ] && grep -qw hypervisor /proc/cpuinfo && HW_VIRT=kvm

    # GPUs: PCI class 0300 (VGA), 0302 (3D), 0380 (display)
    local gpus; gpus="$(lspci -nn 2>/dev/null | grep -E '\[03(00|02|80)\]')"
    HW_GPU_LIST="$(echo "$gpus" | sed 's/^[0-9a-f:.]* //' | tr '\n' ';')"
    HW_GPU_INTEL=n; HW_GPU_AMD=n; HW_GPU_NVIDIA=n; HW_GPU_VIRT=n; HW_NVIDIA_GEN=none
    grep -q '\[8086:' <<<"$gpus" && HW_GPU_INTEL=y
    grep -q '\[1002:' <<<"$gpus" && HW_GPU_AMD=y
    grep -Eq '\[(1af4|1234|1b36|15ad|80ee|1414):' <<<"$gpus" && HW_GPU_VIRT=y
    if grep -q '\[10de:' <<<"$gpus"; then
        HW_GPU_NVIDIA=y
        local code; code="$(echo "$gpus" | grep '\[10de:' | grep -oE '\b(GB|GH|AD|GA|TU|GV|GP|GM|GK|GF|G|NV)[0-9]{2,3}[A-Z]?\b' | head -1)"
        case "$code" in
            GB*)          HW_NVIDIA_GEN=blackwell ;;   # needs the open kernel module
            AD*|GA*|TU*|GH*) HW_NVIDIA_GEN=modern ;;   # Turing and newer: current driver branch
            GV*|GP*|GM*)  HW_NVIDIA_GEN=legacy580 ;;   # Maxwell/Pascal/Volta: 580 branch is the last
            "")           HW_NVIDIA_GEN=modern ;;      # unknown name: assume current
            *)            HW_NVIDIA_GEN=nouveau ;;     # Kepler and older: no driver for current kernels
        esac
    fi
    HW_WIFI_INTEL=n; grep -E '\[0280\]' <<<"$(lspci -nn 2>/dev/null)" | grep '\[8086:' >/dev/null && HW_WIFI_INTEL=y
    HW_LAPTOP=n; ls /sys/class/power_supply/BAT* >/dev/null 2>&1 && HW_LAPTOP=y

    # VIDEO_CARDS for mesa / xorg
    local vc=""
    [ "$HW_GPU_INTEL" = y ] && vc+=" intel"
    [ "$HW_GPU_AMD" = y ]   && vc+=" amdgpu radeonsi"
    if [ "$HW_GPU_NVIDIA" = y ]; then
        case "$HW_NVIDIA_GEN" in nouveau) vc+=" nouveau nvk zink" ;; *) vc+=" nvidia" ;; esac
    fi
    if [ "$HW_GPU_VIRT" = y ] || [ "$HW_VIRT" != none ]; then
        case "$HW_VIRT" in vmware|virtualbox) vc+=" vmware" ;; *) vc+=" virgl" ;; esac
    fi
    [ -z "$vc" ] && vc=" virgl"
    HW_VIDEO_CARDS="$(echo $vc | tr ' ' '\n' | awk '!s[$0]++' | tr '\n' ' ' | sed 's/ $//')"

    # Parallelism sized for LTO (about 2 GB per compile job, swap counted at half)
    local mem_for_jobs=$(( HW_RAM_GB + GI_SWAP_GB / 2 ))
    HW_JOBS=$(( mem_for_jobs / 2 )); [ "$HW_JOBS" -gt "$HW_NPROC" ] && HW_JOBS=$HW_NPROC; [ "$HW_JOBS" -lt 1 ] && HW_JOBS=1
    HW_PKG_JOBS=$(( HW_RAM_GB / 6 )); [ "$HW_PKG_JOBS" -gt $(( HW_NPROC / 4 + 1 )) ] && HW_PKG_JOBS=$(( HW_NPROC / 4 + 1 )); [ "$HW_PKG_JOBS" -gt 4 ] && HW_PKG_JOBS=4; [ "$HW_PKG_JOBS" -lt 1 ] && HW_PKG_JOBS=1
    HW_HEAVY_JOBS=$(( HW_RAM_GB * 2 / 5 )); [ "$HW_HEAVY_JOBS" -gt "$HW_JOBS" ] && HW_HEAVY_JOBS=$HW_JOBS; [ "$HW_HEAVY_JOBS" -lt 1 ] && HW_HEAVY_JOBS=1
}

HW_VARS=(HW_FIRMWARE HW_NPROC HW_RAM_GB HW_CPU_VENDOR HW_CPU_MODEL HW_VIRT HW_GPU_LIST HW_GPU_INTEL HW_GPU_AMD
         HW_GPU_NVIDIA HW_GPU_VIRT HW_NVIDIA_GEN HW_WIFI_INTEL HW_LAPTOP HW_VIDEO_CARDS HW_JOBS HW_PKG_JOBS HW_HEAVY_JOBS
         GI_SWAP_GB)
CFG_VARS=(GI_USER GI_USER_HASH GI_ROOT_HASH GI_HOSTNAME GI_TIMEZONE GI_LOCALE GI_KEYMAP GI_DISK GI_FS
          GI_ANDROID GI_AUTOLOGIN GI_DESKTOP GI_THEME GI_PROMPT)

# =============================================================================================
#                                   LIVE ISO SIDE
# =============================================================================================
live_preflight() {
    header "Pre-flight checks"
    [ "$EUID" -eq 0 ] || die "Run me as root: sudo bash $GI_SELF"
    [ "$(uname -m)" = x86_64 ] || die "This installer is for amd64 (x86_64) machines only."
    local t
    for t in sgdisk partprobe wipefs mkfs.fat mkfs.btrfs mkfs.ext4 mkfs.xfs lsblk blkid lspci curl gpg openssl tar xz sha512sum arch-chroot udevadm; do
        command -v "$t" >/dev/null || die "Missing tool '$t'. Boot the official Gentoo minimal ISO."
    done
    # The official ISO boots with 'nodhcp': bring wired networking up ourselves.
    if ! curl -fsS --max-time 10 -o /dev/null https://distfiles.gentoo.org/; then
        info "No internet yet: starting DHCP on the wired interfaces..."
        command -v dhcpcd >/dev/null && dhcpcd -w -t 40 >/dev/null 2>&1
        sleep 3
        curl -fsS --max-time 15 -o /dev/null https://distfiles.gentoo.org/ || die "No internet connection.
  Wired: plug the cable and run me again.  Wi-Fi: run 'net-setup', connect, then run me again."
    fi
    ok "Internet works"
    # A wrong clock breaks TLS and signature checks.
    if command -v chronyd >/dev/null; then chronyd -q 'pool pool.ntp.org iburst' >/dev/null 2>&1 && ok "Clock synced ($(date -u '+%F %T') UTC)"; fi
}

pick_disk() {
    local live_dev; live_dev="$(findmnt -no SOURCE /run/initramfs/live 2>/dev/null | sed 's/[0-9]*$//;s/p$//')"
    mapfile -t DISKS < <(lsblk -dnpbo NAME,SIZE,TYPE,RO,TRAN,MODEL | awk -v live="$live_dev" -v min=$((GI_MIN_DISK_GB*1000*1000*1000)) \
        '$3=="disk" && $4=="0" && $1!=live && $1 !~ /zram|loop/ && $2>=min {sz=$2/1000/1000/1000; m=""; for(i=6;i<=NF;i++) m=m" "$i; printf "%s  %.0fGB  %s%s\n",$1,sz,$5,m}')
    [ "${#DISKS[@]}" -gt 0 ] || die "No usable disk of at least ${GI_MIN_DISK_GB} GB found."
    echo "Disks (everything on the chosen one will be ERASED):"
    local i; for i in "${!DISKS[@]}"; do printf '  %d) %s\n' $((i+1)) "${DISKS[$i]}"; done
    local n
    while :; do
        read -r -p "Disk number: " n </dev/tty
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#DISKS[@]}" ] && break
    done
    GI_DISK="$(echo "${DISKS[$((n-1))]}" | awk '{print $1}')"
}

pick_desktop() {
    echo "Desktop:"
    local i n; for i in "${!DESKTOPS[@]}"; do printf '  %d) %s\n' $((i+1)) "$(desktop_desc "${DESKTOPS[$i]}")"; done
    while :; do
        read -r -p "Choice [1]: " n </dev/tty; n="${n:-1}"
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#DESKTOPS[@]}" ] && break
    done
    GI_DESKTOP="${DESKTOPS[$((n-1))]}"
}

pick_theme() {
    local ids; read -r -a ids <<<"$(theme_ids_for "$GI_DESKTOP")"
    echo "Theme (optional, open the link on your phone to see it):"
    echo "  0) none - keep the desktop's own look"
    local i n; for i in "${!ids[@]}"; do printf '  %d) %s\n     %s\n' $((i+1)) "$(theme_desc "${ids[$i]}")" "$(theme_url "${ids[$i]}" "$GI_DESKTOP")"; done
    while :; do
        read -r -p "Choice [0]: " n </dev/tty; n="${n:-0}"
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -le "${#ids[@]}" ] && break
    done
    if [ "$n" -eq 0 ]; then GI_THEME=none; else GI_THEME="${ids[$((n-1))]}"; fi
}

PROMPTS=(compact oneline twoline)
prompt_example() {  # how the terminal looks after "cd Desktop" with each prompt style
    case "$1" in
        oneline) printf '     ~ ❯ cd Desktop\n\n     ~/Desktop ❯\n' ;;
        compact) printf '     ~ ❯ cd Desktop\n     ~/Desktop ❯\n' ;;
        twoline) printf '     ~\n     ❯ cd Desktop\n\n     ~/Desktop\n     ❯\n' ;;
    esac
}
prompt_desc() { case "$1" in oneline) echo "one line" ;; compact) echo "one line, no empty line between commands" ;; twoline) echo "two lines (path above, starship default)" ;; esac; }
pick_prompt() {
    echo "Terminal prompt (zsh + starship):"
    local i n; for i in "${!PROMPTS[@]}"; do printf '  %d) %s\n' $((i+1)) "$(prompt_desc "${PROMPTS[$i]}")"; prompt_example "${PROMPTS[$i]}"; done
    while :; do
        read -r -p "Choice [1]: " n </dev/tty; n="${n:-1}"
        [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le "${#PROMPTS[@]}" ] && break
    done
    GI_PROMPT="${PROMPTS[$((n-1))]}"
}
write_starship() {  # write_starship HOME: prompt style GI_PROMPT; never over a starship.toml that is not ours
    local f="$1/.config/starship.toml"
    [ -e "$f" ] && ! grep -q '^# gi: prompt' "$f" && return 0
    mkdir -p "$1/.config"
    case "${GI_PROMPT:-compact}" in
        oneline) printf '# gi: prompt oneline\n[line_break]\ndisabled = true\n' > "$f" ;;
        compact) printf '# gi: prompt compact\nadd_newline = false\n\n[line_break]\ndisabled = true\n' > "$f" ;;
        *)       rm -f "$f" ;;   # twoline = starship's own default
    esac
}

live_questions() {
    header "A few questions - after these, no more input is needed"
    ask GI_USER "Username" ""
    while ! [[ "$GI_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; do warn "lowercase letters, digits, - and _ only"; ask GI_USER "Username" ""; done
    ask_pw GI_USER_HASH "$GI_USER"
    if ask_yn "Use the same password for root?" y; then GI_ROOT_HASH="$GI_USER_HASH"; else ask_pw GI_ROOT_HASH root; fi
    ask GI_HOSTNAME "Hostname" "gentoo"
    while :; do ask GI_TIMEZONE "Timezone" "Europe/Athens"; [ -f "/usr/share/zoneinfo/$GI_TIMEZONE" ] && break; warn "Unknown timezone (examples: Europe/Athens, Europe/London, America/New_York)"; done
    ask GI_LOCALE "Language/locale" "en_US.UTF-8"
    ask GI_KEYMAP "Console keyboard layout" "us"
    pick_disk
    echo "Root filesystem:  1) btrfs (default, as in the guide)  2) ext4  3) xfs"
    local f; read -r -p "Choice [1]: " f </dev/tty
    case "${f:-1}" in 2) GI_FS=ext4 ;; 3) GI_FS=xfs ;; *) GI_FS=btrfs ;; esac
    pick_desktop
    pick_theme
    pick_prompt
    GI_ANDROID=n; ask_yn "Install the Android / development build tools (adb, repo, kotlin, soong tmp)?" y && GI_ANDROID=y
    GI_AUTOLOGIN=n; ask_yn "Log in to the desktop automatically (no password at boot)?" n && GI_AUTOLOGIN=y
}

live_load_answers() {
    local f="$1"; [ -r "$f" ] || die "Cannot read answers file $f"
    # shellcheck disable=SC1090
    source "$f"
    local v; for v in GI_USER GI_USER_HASH GI_HOSTNAME GI_TIMEZONE GI_LOCALE GI_KEYMAP GI_DISK GI_FS; do
        [ -n "${!v:-}" ] || die "answers file: $v is missing"
    done
    GI_ROOT_HASH="${GI_ROOT_HASH:-$GI_USER_HASH}"; GI_ANDROID="${GI_ANDROID:-y}"; GI_AUTOLOGIN="${GI_AUTOLOGIN:-n}"
    GI_DESKTOP="${GI_DESKTOP:-plasma}"; GI_THEME="${GI_THEME:-none}"; GI_PROMPT="${GI_PROMPT:-compact}"
    [[ " ${PROMPTS[*]} " == *" $GI_PROMPT "* ]] || die "answers file: GI_PROMPT must be one of: ${PROMPTS[*]}"
    [[ " ${DESKTOPS[*]} " == *" $GI_DESKTOP "* ]] || die "answers file: GI_DESKTOP must be one of: ${DESKTOPS[*]}"
    [ "$GI_THEME" = none ] || [[ " $(theme_ids_for "$GI_DESKTOP") " == *" $GI_THEME "* ]] \
        || die "answers file: GI_THEME for $GI_DESKTOP must be none or one of: $(theme_ids_for "$GI_DESKTOP")"
    [ -b "$GI_DISK" ] || die "answers file: $GI_DISK is not a block device"
}

live_summary_confirm() {
    header "Summary"
    cat <<EOF
  User / host      : $GI_USER @ $GI_HOSTNAME
  Timezone, locale : $GI_TIMEZONE, $GI_LOCALE, keymap $GI_KEYMAP
  Disk             : $GI_DISK  ($(lsblk -dno SIZE,MODEL "$GI_DISK" | xargs))  -> ALL DATA ERASED
  Filesystem       : $GI_FS   (+ ${GI_SWAP_GB} GB swap file)
  Firmware         : $HW_FIRMWARE
  CPU              : $HW_CPU_MODEL ($HW_NPROC threads, $HW_CPU_VENDOR), RAM ${HW_RAM_GB} GB
  GPU(s)           : ${HW_GPU_LIST:-none detected}
  VIDEO_CARDS      : $HW_VIDEO_CARDS   (NVIDIA driver: $HW_NVIDIA_GEN)
  Virtual machine  : $HW_VIRT
  Build parallelism: make -j$HW_JOBS, $HW_PKG_JOBS packages at once
  Flags            : -march=native -O3 -flto -fgraphite (automatic fallback per package)
  Desktop          : $(desktop_desc "$GI_DESKTOP" | sed 's/  */ /g')
  Prompt           : $(prompt_desc "${GI_PROMPT:-compact}")
  Theme            : $GI_THEME   (OpenRC, ~amd64, autologin=$GI_AUTOLOGIN, Android tools=$GI_ANDROID)
EOF
    [ "${GI_CONFIRM:-}" = yes ] && return 0
    local c; read -r -p "Type ERASE to wipe $GI_DISK and start: " c </dev/tty
    [ "$c" = ERASE ] || die "Not confirmed, nothing was changed."
}

part_names() {  # sets GI_PART_BOOT GI_PART_ROOT from the real partition table (works for sda, nvme0n1, mmcblk0...)
    udevadm settle
    mapfile -t _parts < <(lsblk -lnpo NAME,TYPE "$GI_DISK" | awk '$2=="part"{print $1}')
    GI_PART_BOOT="${_parts[0]:-}"; GI_PART_ROOT="${_parts[1]:-}"
    [ -b "$GI_PART_BOOT" ] && [ -b "$GI_PART_ROOT" ] || die "Could not find the new partitions on $GI_DISK"
}

live_partition() {
    swapoff -a 2>/dev/null
    # the tmux "log" window tails a log on the old target and keeps it busy: stop that tail
    # (its loop sleeps 5 s, then follows the new install's log once it exists)
    pkill -f "tail -n 40 -F $GI_TARGET" 2>/dev/null; sleep 1
    umount -R "$GI_TARGET" 2>/dev/null
    # anything from this disk still mounted?
    [ -n "$(lsblk -lnpo MOUNTPOINT "$GI_DISK" | tr -d '[:space:]')" ] && die "$GI_DISK is in use (mounted). Unmount it first."
    wipefs -af "$GI_DISK" >/dev/null
    sgdisk --zap-all "$GI_DISK" >/dev/null 2>&1
    if [ "$HW_FIRMWARE" = uefi ]; then
        sgdisk -n1:1MiB:+600MiB -t1:ef00 -c1:EFI -n2:0:0 -t2:8304 -c2:RootFS "$GI_DISK" || return 1
    else
        sgdisk -n1:1MiB:+2MiB -t1:ef02 -c1:BIOSBOOT -n2:0:0 -t2:8304 -c2:RootFS "$GI_DISK" || return 1
    fi
    partprobe "$GI_DISK"; udevadm settle; sleep 2
    part_names
    [ "$HW_FIRMWARE" = uefi ] && { mkfs.fat -F32 -n EFI "$GI_PART_BOOT" >/dev/null || return 1; }
    case "$GI_FS" in
        btrfs) mkfs.btrfs -f -L gentoo-root "$GI_PART_ROOT" >/dev/null ;;
        ext4)  mkfs.ext4 -F -L gentoo-root "$GI_PART_ROOT" >/dev/null ;;
        xfs)   mkfs.xfs -f -L gentoo-root "$GI_PART_ROOT" >/dev/null ;;
    esac || return 1
    ok "$GI_DISK partitioned: $GI_PART_BOOT ($([ "$HW_FIRMWARE" = uefi ] && echo EFI || echo BIOS boot)), $GI_PART_ROOT ($GI_FS)"
}

root_mount_opts() { case "$GI_FS" in btrfs) echo "noatime,compress=zstd:1" ;; *) echo "noatime" ;; esac; }

live_mount() {
    part_names
    mkdir -p "$GI_TARGET"
    mountpoint -q "$GI_TARGET" || mount -o "$(root_mount_opts)" "$GI_PART_ROOT" "$GI_TARGET" || return 1
    if [ "$HW_FIRMWARE" = uefi ]; then
        mkdir -p "$GI_TARGET/efi"
        mountpoint -q "$GI_TARGET/efi" || mount "$GI_PART_BOOT" "$GI_TARGET/efi" || return 1
    fi
    mkdir -p "$GI_TARGET$GI_DIR/logs"; chmod 700 "$GI_TARGET$GI_DIR"
}

swap_path() { case "$GI_FS" in btrfs) echo /swap_vol/swapfile ;; *) echo /swapfile ;; esac; }

live_swap() {   # swap file on the target: used while building (LTO is memory hungry) and after boot
    local sp; sp="$GI_TARGET$(swap_path)"
    if [ ! -f "$sp" ]; then
        if [ "$GI_FS" = btrfs ]; then
            btrfs subvolume create "$GI_TARGET/swap_vol" >/dev/null || return 1
            btrfs filesystem mkswapfile --size "${GI_SWAP_GB}g" "$sp" >/dev/null || return 1
        else
            fallocate -l "${GI_SWAP_GB}G" "$sp" || return 1
            chmod 600 "$sp"; mkswap "$sp" >/dev/null || return 1
        fi
    fi
    swapon "$sp" 2>/dev/null || grep -q "$sp" <<<"$(swapon --show)" || return 1
    ok "Swap file $(swap_path) (${GI_SWAP_GB} GB) active"
}

fetch() {       # fetch URL OUT  (resumable, retries)
    local i; for i in 1 2 3 4 5; do
        curl -fL --retry 3 --connect-timeout 20 -C - -o "$2" "$1" && return 0
        warn "download failed (try $i/5): $1"; sleep $((i * 10))
    done
    return 1
}

live_stage3() {
    cd "$GI_TARGET" || return 1
    local ptr path name
    ptr="$(curl -fsSL "$GI_AUTOBUILDS/latest-stage3-amd64-$GI_STAGE3_FLAVOR.txt")" || return 1
    path="$(echo "$ptr" | grep -E '^[0-9TZ]+/stage3-.*\.tar\.xz' | awk '{print $1}' | head -1)"
    [ -n "$path" ] || { err "could not parse the latest stage3 pointer"; return 1; }
    name="$(basename "$path")"
    info "Latest stage3: $name"
    fetch "$GI_AUTOBUILDS/$path" "$name" || return 1
    fetch "$GI_AUTOBUILDS/$path.asc" "$name.asc" || return 1
    fetch "$GI_AUTOBUILDS/$path.DIGESTS" "$name.DIGESTS" || return 1
    # 1) OpenPGP signature with the Gentoo release key shipped on the ISO
    local key=/usr/share/openpgp-keys/gentoo-release.asc
    if [ -r "$key" ]; then
        local gh; gh="$(mktemp -d)"
        gpg --homedir "$gh" --quiet --import "$key" 2>/dev/null
        if gpg --homedir "$gh" --quiet --verify "$name.asc" "$name" 2>/dev/null; then ok "stage3 signature is valid (Gentoo release key)"
        else rm -rf "$gh"; rm -f "$name"; err "stage3 signature check FAILED - file deleted, re-run to download again"; return 1; fi
        rm -rf "$gh"
    else
        warn "Gentoo release key not on this ISO, checking SHA512 only"
    fi
    # 2) checksum
    local want got
    want="$(awk '/SHA512 HASH/{getline; if ($2 !~ /CONTENTS/) {print $1; exit}}' "$name.DIGESTS")"
    got="$(sha512sum "$name" | awk '{print $1}')"
    [ -n "$want" ] && [ "$want" = "$got" ] || { rm -f "$name"; err "stage3 SHA512 mismatch - deleted, re-run"; return 1; }
    ok "stage3 SHA512 matches"
    info "Extracting stage3..."
    tar xpf "$name" --xattrs-include='*.*' --numeric-owner -C "$GI_TARGET" || return 1
    rm -f "$name" "$name.asc" "$name.DIGESTS"
    cd / || true
}

live_install_self() {
    install -m 0755 "$GI_SELF" "$GI_TARGET/usr/local/sbin/gentoo-autoinstall"
    save_kv "$GI_TARGET$GI_DIR/config" "${CFG_VARS[@]}"
    save_kv "$GI_TARGET$GI_DIR/hw.conf" "${HW_VARS[@]}"
}

live_chroot() {
    cp -L /etc/resolv.conf "$GI_TARGET/etc/resolv.conf"
    local m; for m in dev/pts dev/shm dev proc sys run tmp; do   # leftovers of an interrupted run
        mountpoint -q "$GI_TARGET/$m" && umount -R "$GI_TARGET/$m" 2>/dev/null
    done
    arch-chroot "$GI_TARGET" /usr/local/sbin/gentoo-autoinstall --chroot
}

live_fstab() {
    part_names
    local ru bu
    ru="$(blkid -s UUID -o value "$GI_PART_ROOT")"
    {
        echo "# /etc/fstab: generated by gentoo-autoinstall $GI_VERSION"
        echo "# <fs>                                      <mountpoint> <type>  <opts>                  <dump> <pass>"
        case "$GI_FS" in
            btrfs) echo "UUID=$ru  /            btrfs   $(root_mount_opts)   0 0" ;;
            *)     echo "UUID=$ru  /            $GI_FS    $(root_mount_opts)   0 1" ;;
        esac
        if [ "$HW_FIRMWARE" = uefi ]; then
            bu="$(blkid -s UUID -o value "$GI_PART_BOOT")"
            echo "UUID=$bu                                  /efi         vfat    umask=0077,noatime      0 2"
        fi
        echo "$(swap_path)                          none         swap    sw,pri=10               0 0"
        echo "tmpfs                                      /tmp         tmpfs   size=50%,mode=1777,noatime 0 0"
        if [ "$GI_ANDROID" = y ]; then
            echo "# Android builds: RAM-backed soong tmp, e.g. bind your tree's out/soong here:"
            echo "# /home/BUILDS/<rom>/out/soong          /tmp/soong   none    rw,bind,noatime,nofail  0 0"
        fi
    } > "$GI_TARGET/etc/fstab"
    ok "fstab written"
}

live_finish() {
    swapoff "$GI_TARGET$(swap_path)" 2>/dev/null
    sync
    umount -R "$GI_TARGET" 2>/dev/null || umount -lR "$GI_TARGET"
}

banner_done() {
    printf '\a\n%s' "$c_grn"
    cat <<'EOF'
   ##################################################################
   #                                                                #
   #      Gentoo installation is done, please reboot!               #
   #                                                                #
   #      Remove the USB stick / ISO, then type:   reboot           #
   #                                                                #
   ##################################################################
EOF
    printf '%s\n' "$c_off"
    [ -s "$GI_REPORT_COPY" ] && { echo "Report of what was installed / skipped:"; cat "$GI_REPORT_COPY"; }
}

find_existing_install() {   # an unfinished installation on some disk? -> sets GI_RESUME_PART
    GI_RESUME_PART=""
    local p mnt
    # still mounted from a run in this same live session?
    if mountpoint -q "$GI_TARGET" && [ -f "$GI_TARGET$GI_DIR/config" ] && ! grep -qx install-complete "$GI_TARGET$GI_DIR/state" 2>/dev/null; then
        GI_RESUME_PART="$(findmnt -no SOURCE "$GI_TARGET" | sed 's/\[.*\]$//')"; return 0
    fi
    for p in $(blkid -t LABEL=gentoo-root -o device 2>/dev/null); do
        mnt="$(mktemp -d)"
        if mount -o ro "$p" "$mnt" 2>/dev/null; then
            if [ -f "$mnt$GI_DIR/config" ] && ! grep -qx install-complete "$mnt$GI_DIR/state" 2>/dev/null; then GI_RESUME_PART="$p"; fi
            umount "$mnt"
        fi
        rmdir "$mnt"
        [ -n "$GI_RESUME_PART" ] && return 0
    done
    return 1
}

live_main() {
    GI_ROOTPFX="$GI_TARGET"
    live_preflight
    local resume=n
    if find_existing_install; then
        warn "Found an unfinished Gentoo installation on $GI_RESUME_PART."
        if [ -n "${GI_ANSWERS:-}" ]; then resume=y; info "answers mode: resuming it automatically (no data is erased)"
        else ask_yn "Resume it (no data is erased)?" y && resume=y; fi
    fi
    if [ "$resume" = y ]; then
        mkdir -p "$GI_TARGET"; mountpoint -q "$GI_TARGET" || mount "$GI_RESUME_PART" "$GI_TARGET" || die "cannot mount $GI_RESUME_PART"
        # shellcheck disable=SC1090
        source "$GI_TARGET$GI_DIR/config"; source "$GI_TARGET$GI_DIR/hw.conf"
        detect_hw                                   # refresh tuning with this version's rules (GI_SWAP_GB kept)
        GI_DISK="/dev/$(lsblk -no PKNAME "$GI_RESUME_PART" | head -1)"     # device names can change between boots
    else
        if [ -n "${GI_ANSWERS:-}" ]; then live_load_answers "$GI_ANSWERS"; else live_questions; fi
        local ram; ram=$(( ($(awk '/^MemTotal/{print $2}' /proc/meminfo) + 524288) / 1048576 ))
        GI_SWAP_GB=$ram; [ "$GI_SWAP_GB" -lt 8 ] && GI_SWAP_GB=8; [ "$GI_SWAP_GB" -gt 32 ] && GI_SWAP_GB=32
        detect_hw
        live_summary_confirm
        # fresh install: the state file lives on the disk we are about to create
        live_partition || die "partitioning failed"
    fi
    live_mount || die "mounting failed"
    GI_LOGROOT="$GI_TARGET$GI_DIR/logs"; GI_MAINLOG="$GI_LOGROOT/install.log"
    GI_REPORT_COPY="$GI_TARGET$GI_DIR/report.txt"
    touch "$(state_file)"
    done_step partition || mark_step partition
    run_step swap        live_swap
    run_step stage3      live_stage3
    live_install_self                                  # always refresh the script copy + config
    grep -q "$(swap_path)" <<<"$(swapon --show)" || live_swap
    if ! grep -qx chroot-complete "$(state_file)"; then
        header "Building Gentoo inside the new system (this is the long part)"
        info "Full log: $GI_LOGROOT/  (second tmux window: Ctrl+b then n)"
        live_chroot || die "the build inside the new system stopped (see $GI_LOGROOT)"
    fi
    grep -qx chroot-complete "$(state_file)" || die "the build inside the new system did not finish"
    run_step fstab live_fstab
    cp "$GI_REPORT_COPY" /tmp/gentoo-install-report.txt 2>/dev/null; GI_REPORT_COPY=/tmp/gentoo-install-report.txt
    done_step install-complete || mark_step install-complete
    live_finish
    banner_done
}

live_status() {
    local p="$GI_TARGET"
    mountpoint -q "$p" || { find_existing_install && { mount -o ro "$GI_RESUME_PART" /mnt 2>/dev/null; p=/mnt; }; }
    echo "Finished steps:"; sed 's/^/  - /' "$p$GI_DIR/state" 2>/dev/null
    echo "Last lines of the log:"; tail -5 "$p$GI_DIR/logs/install.log" 2>/dev/null
    [ -f "$p/var/log/emerge.log" ] && { echo "Last package activity:"; grep -E '>>> emerge|::: completed' "$p/var/log/emerge.log" | tail -3; }
    [ "$p" = /mnt ] && umount /mnt
}

# =============================================================================================
#                                  INSIDE THE NEW SYSTEM
# =============================================================================================
ETC_P=/etc/portage

# ---- package sets (from the guide, names updated to today's Gentoo tree) ---------------------
PKG_ESSENTIALS=(net-misc/aria2 sys-fs/btrfs-progs dev-util/ccache dev-util/colorgcc app-portage/cpuid2cpuflags
    dev-util/debugedit app-eselect/eselect-repository sys-apps/fakeroot sys-devel/gcc app-portage/gentoolkit
    dev-vcs/git dev-vcs/git-lfs app-admin/sudo app-misc/resolve-march-native sys-apps/pciutils)

PKG_DEVTOOLS=(dev-util/android-tools net-misc/aria2 sys-apps/bat net-misc/bridge-utils app-portage/command-not-found
    sys-apps/dtc app-eselect/eselect-timezone dev-python/feedparser sys-apps/i2c-tools media-gfx/imagemagick app-misc/jq
    dev-lang/kotlin-bin llvm-runtimes/libcxx llvm-runtimes/libcxxabi dev-libs/libvoikko dev-libs/libxslt llvm-core/lld
    app-arch/lzip app-arch/lzlib dev-python/matplotlib sys-libs/ncurses-compat dev-util/ostree dev-python/pip
    media-gfx/pngcrush dev-util/premake sys-apps/pv dev-vcs/repo dev-python/requests sys-apps/ripgrep dev-lang/rust-bin
    sys-process/schedtool dev-util/shellcheck net-misc/streamlink app-text/xmlstarlet app-arch/zip)

PKG_FIRMWARE=(sys-firmware/alsa-firmware sys-kernel/dracut sys-kernel/installkernel sys-kernel/linux-firmware
    sys-firmware/sof-firmware sys-boot/plymouth)

PKG_MTP=(gnome-base/gvfs media-libs/libmtp)

# Shared by every desktop: no KDE, no Qt
PKG_GUI_COMMON=(app-admin/system-config-printer app-crypt/gocryptfs app-misc/wayland-utils app-text/pdfjam app-text/qpdf dev-debug/gdb
    dev-lang/mujs dev-lang/sassc dev-libs/gumbo dev-libs/libsass dev-libs/spdlog dev-libs/xapian
    dev-python/dbus-python dev-python/psutil dev-python/pycups dev-python/pygdbmi media-libs/libexif
    net-mail/mailutils net-misc/socat net-print/cups-browsed net-print/cups-filters net-print/cups-meta
    net-print/cups-pk-helper net-print/libcupsfilters net-print/libppd sys-apps/smartmontools
    sys-apps/xdg-desktop-portal-gtk sys-auth/seatd sys-block/dust sys-fs/cryfs sys-fs/duf sys-fs/fuse
    x11-misc/xsettingsd net-misc/networkmanager)

# One list per desktop: the piece that makes it that desktop (session, panel, file manager, applets, login screen)
PKG_DE_PLASMA=(app-cdr/dolphin-plugins-mountiso dev-qt/qttools dev-qt/qtwayland dev-qt/qtpositioning gui-apps/xwaylandvideobridge
    kde-apps/ark kde-apps/dolphin kde-apps/dolphin-plugins-common kde-apps/kate kde-apps/kate-addons
    kde-apps/khelpcenter kde-apps/konsole kde-frameworks/bluez-qt kde-frameworks/ktexttemplate
    kde-frameworks/modemmanager-qt kde-frameworks/networkmanager-qt kde-frameworks/purpose kde-misc/colord-kde
    kde-plasma/kdeplasma-addons kde-plasma/bluedevil kde-plasma/breeze-gtk kde-plasma/kde-cli-tools kde-plasma/kgamma
    kde-plasma/kde-gtk-config kde-plasma/kinfocenter kde-plasma/kmenuedit kde-plasma/kscreen kde-plasma/ksshaskpass
    kde-plasma/ksystemstats kde-plasma/kwallet-pam kde-plasma/kwrited kde-plasma/ocean-sound-theme
    kde-plasma/plasma-browser-integration kde-plasma/plasma-desktop kde-plasma/plasma-firewall kde-plasma/plasma-nm
    kde-plasma/plasma-pa kde-plasma/plasma-thunderbolt kde-plasma/plasma-workspace-wallpapers kde-plasma/plymouth-kcm
    kde-plasma/powerdevil kde-plasma/print-manager kde-plasma/qqc2-breeze-style kde-plasma/sddm-kcm
    kde-plasma/spectacle kde-plasma/systemsettings kde-plasma/xdg-desktop-portal-kde media-gfx/nomacs
    media-libs/pulseaudio-qt sys-block/partitionmanager x11-misc/appmenu-gtk-module gui-apps/sddm kde-plasma/oxygen
    x11-themes/kvantum kde-apps/kde-dev-utils media-libs/ksanecore app-cdr/isoimagewriter kde-apps/ffmpegthumbs
    kde-apps/audiocd-kio media-plugins/gst-plugins-qt6 net-libs/kdsoap kde-apps/kio-extras)

PKG_DE_GNOME=(gnome-base/gnome-light gnome-base/gdm gnome-extra/gnome-tweaks gnome-extra/gnome-shell-extensions
    gnome-base/nautilus gnome-extra/gnome-system-monitor gnome-extra/gnome-calculator gui-apps/gnome-console app-arch/file-roller
    media-gfx/loupe sys-apps/xdg-desktop-portal-gnome sys-apps/gnome-disk-utility net-wireless/gnome-bluetooth
    app-editors/gnome-text-editor gnome-extra/gnome-browser-connector media-video/totem gnome-base/gnome-keyring sys-block/gparted)

PKG_DE_XFCE=(xfce-base/xfce4-meta xfce-extra/xfce4-pulseaudio-plugin xfce-extra/xfce4-whiskermenu-plugin
    xfce-extra/xfce4-screenshooter xfce-extra/xfce4-notifyd xfce-extra/xfce4-taskmanager xfce-base/xfce4-power-manager
    xfce-extra/thunar-archive-plugin xfce-base/thunar-volman xfce-base/tumbler x11-terms/xfce4-terminal app-editors/mousepad
    media-gfx/ristretto xfce-extra/xfce4-screensaver app-arch/xarchiver xfce-extra/xfce4-clipman-plugin x11-themes/greybird
    x11-misc/lightdm x11-misc/lightdm-gtk-greeter x11-base/xorg-server gnome-extra/nm-applet net-wireless/blueman
    media-sound/pavucontrol gnome-base/gnome-keyring sys-block/gparted)

PKG_DE_MATE=(mate-base/mate mate-extra/mate-utils mate-extra/mate-media mate-extra/mate-power-manager mate-extra/mate-screensaver
    x11-terms/mate-terminal app-editors/pluma app-arch/engrampa mate-extra/caja-extensions mate-extra/mate-system-monitor
    mate-extra/mate-polkit x11-misc/lightdm x11-misc/lightdm-gtk-greeter x11-base/xorg-server gnome-extra/nm-applet
    net-wireless/blueman media-sound/pavucontrol gnome-base/gnome-keyring sys-block/gparted)

PKG_DE_LABWC=(gui-wm/labwc gui-apps/waybar gui-apps/wofi gui-apps/mako gui-apps/swaybg gui-apps/swayidle gui-apps/swaylock
    gui-apps/grim gui-apps/slurp gui-apps/wl-clipboard gui-apps/kanshi gui-terms/foot xfce-base/thunar xfce-base/thunar-volman
    xfce-base/tumbler xfce-extra/thunar-archive-plugin app-arch/xarchiver app-editors/mousepad media-gfx/ristretto gui-libs/greetd
    gui-apps/tuigreet gui-libs/xdg-desktop-portal-wlr gnome-extra/polkit-gnome gnome-extra/nm-applet net-wireless/blueman
    media-sound/pavucontrol x11-base/xwayland gnome-base/gnome-keyring sys-block/gparted)

PKG_ADMIN=(app-admin/sysklogd net-misc/chrony sys-apps/mlocate sys-apps/usbutils sys-apps/ethtool sys-apps/hdparm sys-process/lsof
    dev-debug/strace net-analyzer/tcpdump sys-process/htop sys-apps/dmidecode sys-apps/smartmontools sys-process/bottom
    sys-apps/nvme-cli sys-fs/lvm2 sys-fs/xfsprogs sys-fs/exfatprogs sys-fs/dosfstools sys-fs/ntfs3g sys-fs/jfsutils
    sys-fs/nilfs-utils sys-fs/reiserfsprogs sys-fs/squashfs-tools sys-fs/udftools sys-fs/mtools net-fs/nfs-utils sys-fs/mdadm
    sys-apps/hwinfo sys-apps/arch-chroot sys-apps/kexec-tools app-portage/eix sys-apps/sg3_utils sys-apps/sdparm sys-fs/dmraid
    sys-fs/f2fs-tools sys-fs/fatresize sys-fs/ddrescue)

PKG_NET=(net-wireless/iw net-wireless/wpa_supplicant net-dns/bind net-dns/dnsmasq net-vpn/openconnect net-vpn/openvpn
    net-vpn/vpnc net-misc/ndisc6 net-analyzer/nmap net-analyzer/traceroute net-firewall/ufw sys-apps/usb_modeswitch
    app-pda/usbmuxd net-dialup/wvdial net-dialup/rp-pppoe net-dialup/xl2tpd net-wireless/wireless-tools net-dialup/pptpclient
    net-misc/inetutils)

PKG_AUDIO=(media-plugins/alsa-plugins media-libs/x264 media-libs/x265 media-libs/libwmf media-sound/wavpack media-libs/rtaudio
    media-libs/portaudio media-video/mjpegtools media-libs/faac media-sound/mp3gain media-sound/alsa-utils net-misc/yt-dlp
    media-video/atomicparsley)

PKG_GRAPHICS=(media-video/libva-utils dev-libs/yajl dev-cpp/yaml-cpp dev-libs/libzip media-gfx/imagemagick
    virtual/imagemagick-tools dev-util/vulkan-tools sys-apps/xdg-desktop-portal sys-apps/xdg-desktop-portal-gtk x11-misc/xdotool
    gui-libs/egl-wayland x11-misc/unclutter-xfixes x11-apps/mesa-progs gnome-extra/mousetweaks)

PKG_CLI=(app-misc/fastfetch app-misc/mc app-shells/starship sys-apps/eza dev-util/dialog app-arch/lzip app-arch/lzma
    app-arch/lzop app-arch/pigz app-arch/plzip app-arch/unace app-arch/unrar app-text/pdftk app-text/discount media-gfx/pstoedit
    media-gfx/fig2dev app-arch/cabextract app-vim/gnupg)

PKG_DEV=(dev-lang/ruby dev-python/versioneer dev-vcs/subversion dev-libs/libgit2-glib dev-libs/libusb-compat
    sys-libs/libudev-compat dev-libs/libfido2 sys-devel/mold sys-kernel/modprobed-db sys-block/gpart app-crypt/swtpm
    app-emulation/cloud-init sys-block/nbd)

PKG_PRINT=(net-print/cups app-admin/system-config-printer media-gfx/sane-backends app-admin/testdisk sys-block/partimage
    app-backup/fsarchiver sys-fs/mtpfs)

PKG_POWER=(sys-auth/rtkit sys-power/power-profiles-daemon sys-apps/preload app-vim/udev-syntax sys-block/io-scheduler-udev-rules
    sys-apps/haveged)

PKG_ZSH=(app-shells/zsh app-shells/gentoo-zsh-completions app-shells/zsh-completions app-shells/zsh-syntax-highlighting)

PKG_MULTIMEDIA=(app-cdr/dvd+rw-tools media-fonts/liberation-fonts media-plugins/gst-plugins-meta app-cdr/cdrdao
    media-plugins/gst-plugins-jpeg media-plugins/gst-plugins-libpng media-plugins/gst-plugins-faac
    media-plugins/gst-plugins-vaapi)

PKG_EXTRAS=(www-client/firefox-bin www-client/microsoft-edge net-im/telegram-desktop-bin app-editors/vscodium sys-process/btop)

# Packages without which the system would not boot or have no desktop: their failure stops the install.
CRITICAL_RE='^(sys-devel/gcc|sys-devel/binutils|sys-libs/glibc|sys-kernel/(gentoo-kernel|installkernel|dracut|linux-firmware)|sys-boot/grub|sys-apps/openrc|sys-auth/elogind|sys-apps/dbus|dev-qt/qt(base|declarative|wayland)|media-libs/mesa|kde-plasma/(plasma-workspace|plasma-desktop|kwin)|gui-apps/sddm|gnome-base/(gnome-shell|gnome-session|gdm)|xfce-base/(xfce4-session|xfwm4|xfce4-panel|xfdesktop)|mate-base/(mate-session-manager|mate-panel)|x11-misc/lightdm|x11-base/xorg-server|gui-wm/labwc|gui-libs/greetd|x11-base/xwayland|net-misc/networkmanager|app-shells/zsh|x11-drivers/nvidia-drivers|app-admin/sudo|dev-lang/python|sys-apps/portage)$'

# ---- make.conf ---------------------------------------------------------------------------------
HARD_FLAGS="-march=native -O3 -pipe -flto=auto -fgraphite-identity -floop-nest-optimize"
NOLTO_FLAGS="-march=native -O3 -pipe -fgraphite-identity -floop-nest-optimize -fno-lto"
SAFE_FLAGS="-march=native -O2 -pipe -fno-lto"
GI_MARCH="-march=native"

# Hybrid CPUs (P-cores + E-cores, e.g. Intel 12th-14th gen) report different L1 cache sizes per core,
# so -march=native expands differently depending on the core and Gentoo's gcc ebuild refuses it
# ("Varying l1-cache-size found", bug #915389). There, -march=native is replaced by exactly what it
# means for this CPU minus the cache sizes (same result as resolve-march-native --drop-cache-sizes):
# the -march name gcc detects + the ISA flags native adds (-m...) or removes (-mno-...).
resolve_march() {       # runs inside the new system (its gcc); sets GI_MARCH and the flag tiers
    GI_MARCH="-march=native"
    local sizes; sizes=$(cat /sys/devices/system/cpu/cpu[0-9]*/cache/index0/size 2>/dev/null | sort -u | wc -l)
    if [ "$sizes" -gt 1 ]; then
        local arch t; arch=$(gcc -Q --help=target -march=native 2>/dev/null | awk '$1=="-march="{print $2; exit}')
        if [ -n "$arch" ] && [ "$arch" != native ]; then
            t=$(mktemp -d)
            gcc -Q --help=target -march=native   2>/dev/null | awk '$2=="[enabled]"{print $1}' | sort > "$t/n"
            gcc -Q --help=target -march="$arch" 2>/dev/null | awk '$2=="[enabled]"{print $1}' | sort > "$t/a"
            GI_MARCH="-march=$arch $(comm -23 "$t/n" "$t/a" | grep '^-m' | tr '\n' ' ')$(comm -13 "$t/n" "$t/a" | grep '^-m' | sed 's/^-m/-mno-/' | tr '\n' ' ')"
            GI_MARCH="${GI_MARCH% }"; rm -rf "$t"
            info "hybrid CPU (different L1 cache per core): -march=native -> $GI_MARCH"
        fi
    fi
    HARD_FLAGS="${HARD_FLAGS/-march=native/$GI_MARCH}"
    NOLTO_FLAGS="${NOLTO_FLAGS/-march=native/$GI_MARCH}"
    SAFE_FLAGS="${SAFE_FLAGS/-march=native/$GI_MARCH}"
    # files written by an earlier run (resume) still say -march=native: switch them too
    if [ "$GI_MARCH" != "-march=native" ]; then
        local f; for f in "$ETC_P/make.conf" "$ETC_P"/env/gi-*.conf; do
            [ -f "$f" ] && grep -q -- '-march=native' "$f" && sed -i "s/-march=native/$GI_MARCH/g" "$f"
        done
    fi
    return 0
}

write_makeconf() {      # write_makeconf safe|hard
    local mode="$1" flags ldflags
    if [ "$mode" = hard ]; then flags="$GI_HARD_FLAGS"; ldflags="\${COMMON_FLAGS} -Wl,-O1 -Wl,--as-needed"
    else flags="$GI_MARCH -O2 -pipe"; ldflags="-Wl,-O1 -Wl,--as-needed"; fi
    local cpuline=""; [ -s "$GI_DIR/cpu_flags" ] && cpuline="CPU_FLAGS_X86=\"$(cat "$GI_DIR/cpu_flags")\""
    local grubp="efi-64"; [ "$HW_FIRMWARE" = bios ] && grubp="pc"
    cat > "$ETC_P/make.conf" <<EOF
# Generated by gentoo-autoinstall $GI_VERSION ($mode flags) for: $HW_CPU_MODEL
# Packages that cannot build with these flags get a lighter tier in /etc/portage/package.env/zz-gentoo-autoinstall

COMMON_FLAGS="$flags"
CFLAGS="\${COMMON_FLAGS}"
CXXFLAGS="\${COMMON_FLAGS}"
FCFLAGS="\${COMMON_FLAGS}"
FFLAGS="\${COMMON_FLAGS}"
LDFLAGS="$ldflags"
RUSTFLAGS="-C target-cpu=native -C opt-level=3"
$cpuline

MAKEOPTS="-j$HW_JOBS -l$HW_NPROC"
EMERGE_DEFAULT_OPTS="--jobs=$HW_PKG_JOBS --load-average=$HW_NPROC --with-bdeps=y"
FEATURES="parallel-fetch"
# Builds yield to the desktop: CPU and disk only when nothing else wants them (full speed when idle)
PORTAGE_NICENESS="19"
PORTAGE_IONICE_COMMAND="ionice -c 3 -p \\\${PID}"

ACCEPT_KEYWORDS="~amd64"
ACCEPT_LICENSE="*"

VIDEO_CARDS="$HW_VIDEO_CARDS"
GRUB_PLATFORMS="$grubp"
USE="dist-kernel ruby_targets_ruby40"
RUBY_TARGETS="ruby40"

LC_MESSAGES=C.UTF-8
EOF
}

write_portage_files() {
    local d
    for d in package.use package.env package.license package.accept_keywords package.mask package.unmask env; do
        [ -f "$ETC_P/$d" ] && mv "$ETC_P/$d" "$ETC_P/$d.stage3"         # convert files to directories
        mkdir -p "$ETC_P/$d"
        [ -f "$ETC_P/$d.stage3" ] && mv "$ETC_P/$d.stage3" "$ETC_P/$d/00-stage3"
    done
    # files autounmask writes into (it uses the last file of each directory)
    touch "$ETC_P/package.use/zz-autounmask" "$ETC_P/package.license/zz-autounmask" "$ETC_P/package.accept_keywords/zz-autounmask"
    # source-built kernel only: else linux-firmware/installkernel pull virtual/dist-kernel -> gentoo-kernel-bin early,
    # nvidia-drivers builds against it, and depclean later removes it (seen 2026-12-12: orphan kernel booted by GRUB)
    echo "sys-kernel/gentoo-kernel-bin" > "$ETC_P/package.mask/dist-kernel-bin"

    cat > "$ETC_P/package.use/gcc" <<'EOF'
sys-devel/gcc lto graphite rust -cet -doc -nls
media-libs/harfbuzz graphite
dev-qt/qt5compat qml
app-text/xmlto text
kde-frameworks/kconfig qml
dev-qt/qtbase libproxy icu
media-libs/freetype harfbuzz
media-libs/libcanberra alsa
EOF
    cat > "$ETC_P/package.use/build-tools" <<'EOF'
x11-libs/wxGTK gstreamer
sys-devel/binutils pgo
net-libs/nodejs lto
dev-lang/python pgo
sys-libs/zlib minizip
www-client/w3m -imlib
sys-libs/libxcrypt system
sys-libs/glibc -crypt
dev-lua/luasocket lua_targets_lua5-3
EOF
    cat > "$ETC_P/package.use/kernel" <<'EOF'
sys-kernel/linux-firmware -compress-xz -compress-zstd -deduplicate redistributable
sys-kernel/installkernel dracut grub
sys-boot/grub mount
EOF
    cat > "$ETC_P/package.use/mtp" <<'EOF'
gnome-base/gvfs mtp udisks
kde-apps/kio-extras mtp
EOF
    cat > "$ETC_P/package.use/DE" <<'EOF'
media-gfx/nomacs plugins raw zip
media-video/ffmpeg opus fdk kvazaar bluray vaapi
kde-frameworks/kio handbook
kde-frameworks/kfilemetadata epub ffmpeg
sys-auth/seatd server
sys-fs/udisks smart
sys-libs/libblockdev smart
x11-libs/libdrm video_cards_radeon video_cards_intel
media-libs/mesa vulkan wayland vaapi llvm
x11-drivers/xf86-video-amdgpu udev
EOF
    cat > "$ETC_P/package.use/components" <<'EOF'
net-libs/gnutls pkcs11 tools
dev-qt/qttools designer
dev-qt/qtpositioning geoclue
sys-fs/lvm2 lvm
virtual/imagemagick-tools postscript
media-gfx/imagemagick postscript
EOF
    cat > "$ETC_P/package.use/multimedia" <<'EOF'
media-video/mpv openal rubberband vaapi vdpau -lua
gui-apps/waybar network pulseaudio tray
media-plugins/gst-plugins-meta theora
media-libs/mlt -lto -glaxnimate frei0r ffmpeg
media-libs/gst-plugins-base theora
media-libs/babl introspection
media-libs/gegl introspection
media-libs/opencv features2d contrib contribdnn
EOF
    # NVIDIA: pick the driver branch that still supports the card
    : > "$ETC_P/package.use/nvidia"; : > "$ETC_P/package.mask/nvidia"
    case "$HW_NVIDIA_GEN" in
        blackwell) echo "x11-drivers/nvidia-drivers kernel-open" > "$ETC_P/package.use/nvidia" ;;
        modern)    echo "x11-drivers/nvidia-drivers -kernel-open" > "$ETC_P/package.use/nvidia" ;;
        legacy580) echo ">=x11-drivers/nvidia-drivers-581" > "$ETC_P/package.mask/nvidia"
                   echo "x11-drivers/nvidia-drivers -kernel-open" > "$ETC_P/package.use/nvidia" ;;
    esac

    # flag tiers used by the automatic fallback
    cat > "$ETC_P/env/gi-nolto.conf" <<EOF
COMMON_FLAGS="$NOLTO_FLAGS"
CFLAGS="$NOLTO_FLAGS"
CXXFLAGS="$NOLTO_FLAGS"
FCFLAGS="$NOLTO_FLAGS"
FFLAGS="$NOLTO_FLAGS"
LDFLAGS="-Wl,-O1 -Wl,--as-needed -fno-lto"
EOF
    cat > "$ETC_P/env/gi-safe.conf" <<EOF
COMMON_FLAGS="$SAFE_FLAGS"
CFLAGS="$SAFE_FLAGS"
CXXFLAGS="$SAFE_FLAGS"
FCFLAGS="$SAFE_FLAGS"
FFLAGS="$SAFE_FLAGS"
LDFLAGS="-Wl,-O1 -Wl,--as-needed -fno-lto"
RUSTFLAGS="-C target-cpu=native"
EOF
    write_uselto_tier
    echo "MAKEOPTS=\"-j$HW_HEAVY_JOBS -l$HW_NPROC\"" > "$ETC_P/env/gi-lowjobs.conf"
    echo "MAKEOPTS=\"-j1\"" > "$ETC_P/env/gi-onejob.conf"
    cat > "$ETC_P/env/wv-template-workaround" <<'EOF'
# Work around GCC/Clang template-body warnings promoted to errors
CXXFLAGS="${CXXFLAGS} -Wno-error=template-body -Wno-template-body"
EOF
    cat > "$ETC_P/package.env/wv-template-workaround" <<'EOF'
net-libs/wvstreams   wv-template-workaround
net-dialup/wvdial   wv-template-workaround
EOF
    # the biggest C++ builds need ~4 GB per job: fewer jobs instead of an OOM kill
    cat > "$ETC_P/package.env/00-heavy" <<'EOF'
dev-qt/qtwebengine gi-lowjobs.conf
llvm-core/llvm gi-lowjobs.conf
llvm-core/clang gi-lowjobs.conf
dev-lang/rust gi-lowjobs.conf
net-libs/nodejs gi-lowjobs.conf
dev-lang/spidermonkey gi-lowjobs.conf
app-office/libreoffice gi-lowjobs.conf
EOF
    touch "$ETC_P/package.env/zz-gentoo-autoinstall"
}

# ---- emerge with automatic recovery ------------------------------------------------------------
# A lighter tier belongs to ONE upstream version: it is written as "~cat/pkg-VERSION" in package.env, so
# when a new version arrives it is built with the hardcore flags again and only falls back if it fails again.
# tiers file: "cat/pkg VERSION tier"   lowjobs file: "cat/pkg VERSION"
cpv_split() {   # cat/pkg-1.2.3-r1 -> "cat/pkg 1.2.3"
    qatom -F '%{CATEGORY}/%{PN} %{PV}' "$1" 2>/dev/null || echo "$1" | sed -E 's/-r[0-9]+$//; s/-([0-9][^-]*)$/ \1/'
}
tier_of() { awk -v p="$1" -v v="$2" '$1==p && $2==v {print $3}' "$GI_DIR/tiers" 2>/dev/null | tail -1; }
drop_lines() {  # drop_lines FILE AWK-CONDITION-ON-$0  (no regex escaping problems with + or .)
    [ -f "$1" ] || return 0
    awk -v p="$3" "!($2)" "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
write_uselto_tier() {
    # gcc: LTO comes from USE=lto (bootstrap-lto), the eclass strips -flto* itself. -fno-lto in its
    # CFLAGS breaks that bootstrap (LTO objects linked without the plugin), so its safe tier has none
    cat > "$ETC_P/env/gi-safe-uselto.conf" <<EOF
COMMON_FLAGS="${SAFE_FLAGS/ -fno-lto/}"
CFLAGS="${SAFE_FLAGS/ -fno-lto/}"
CXXFLAGS="${SAFE_FLAGS/ -fno-lto/}"
FCFLAGS="${SAFE_FLAGS/ -fno-lto/}"
FFLAGS="${SAFE_FLAGS/ -fno-lto/}"
LDFLAGS="-Wl,-O1 -Wl,--as-needed"
EOF
}
# packages whose LTO is switched by USE=lto, not by CFLAGS: their "no LTO" tier is USE=-lto
USE_LTO_PKGS=" sys-devel/gcc "
set_tier() {    # set_tier cat/pkg VERSION hard|nolto|safe|skipped
    local p="$1" v="$2" t="$3" envs=""
    drop_lines "$GI_DIR/tiers" '$1==p' "$p"; echo "$p $v $t" >> "$GI_DIR/tiers"
    case "$t" in nolto) envs="gi-nolto.conf" ;; safe) envs="gi-safe.conf" ;; esac
    if [[ "$USE_LTO_PKGS" == *" $p "* ]]; then
        mkdir -p "$ETC_P/package.use"
        drop_lines "$ETC_P/package.use/zz-gentoo-autoinstall" '$NF=="gi:"p' "$p"
        case "$t" in
            nolto) envs=""; echo "~$p-$v -lto # gi:$p" >> "$ETC_P/package.use/zz-gentoo-autoinstall" ;;
            safe)  envs="gi-safe-uselto.conf"; echo "~$p-$v -lto # gi:$p" >> "$ETC_P/package.use/zz-gentoo-autoinstall" ;;
        esac
    fi
    grep -qx "$p $v" "$GI_DIR/lowjobs" 2>/dev/null && envs+=" gi-onejob.conf"
    drop_lines "$ETC_P/package.env/zz-gentoo-autoinstall" '$NF=="gi:"p' "$p"
    [ -n "$envs" ] && echo "~$p-$v $envs # gi:$p" >> "$ETC_P/package.env/zz-gentoo-autoinstall"
    return 0
}

# collect failed packages from emerge output: "cat/pkg-ver" one per line
parse_failed() {
    {
        grep -oE '^ \*  \([a-z0-9+_.-]+/[^:, ]+' "$1" | sed -E 's/^ \*  \(//'
        grep -oE 'ERROR: [a-z0-9+_.-]+/[^: ]+::[^ ]+ failed' "$1" | sed -E 's/^ERROR: //;s/::.*//'
    } | sort -u
}
failed_phase() { grep -oE "ERROR: $(printf '%s' "$1" | sed 's/[+.]/\\&/g')::[^ ]+ failed \([a-z]+ phase\)" "$2" | grep -oE '[a-z]+ phase' | tail -1; }

save_failure_log() {    # save_failure_log cpv tier
    local cpv="$1" bl="/var/tmp/portage/$1/temp/build.log"
    local out="$GI_DIR/logs/failures/$(echo "$cpv" | tr '/' '_')-$2.log"
    mkdir -p "$GI_DIR/logs/failures"
    [ -f "$bl" ] && tail -n 300 "$bl" > "$out"
    echo "$out"
}
is_oom() { [ -f "$1" ] && grep -qE 'Killed signal terminated program|internal compiler error: Killed|out of memory|Cannot allocate memory|virtual memory exhausted|terminated with signal 9' "$1"; }

# Run one emerge, react to failures. Returns 0 when everything requested is installed.
#   gi_emerge LABEL MODE ATOMS...   MODE = normal | oneshot | reinstall (rebuild what is installed)
gi_emerge() {
    local label="$1" mode="$2"; shift 2
    local -a atoms=("$@") opts
    local log="$GI_DIR/logs/emerge-$label.log" round=0 rc out
    opts=(--verbose --with-bdeps=y --keep-going=y --backtrack=200 --color=n --nospinner --quiet-build=y
          --autounmask=y --autounmask-continue=y --autounmask-use=y --autounmask-license=y --autounmask-keep-masks=y)
    case "$mode" in
        normal)        opts+=(--update --deep --newuse) ;;
        oneshot)       opts+=(--oneshot --update) ;;
        reinstall)     opts+=(--oneshot) ;;
    esac
    local -a excl=() sk
    # packages given up on in an earlier run stay excluded (survives resume)
    mapfile -t sk < <(awk '$3=="skipped"{print $1}' "$GI_DIR/tiers" 2>/dev/null)
    local x; for x in "${sk[@]}"; do excl+=(--exclude "$x"); done
    while :; do
        round=$((round + 1))
        [ "$round" -gt 30 ] && { err "$label: gave up after 30 rounds"; return 1; }
        if [ "$mode" = reinstall ]; then     # only what is not rebuilt yet (rounds and resumes never redo work)
            mapfile -t atoms < <(installed_rebuild_set)
            [ "${#atoms[@]}" -eq 0 ] && { ok "$label: done"; return 0; }
        fi
        out="$GI_DIR/logs/.emerge-$label-round$round.out"
        info "$label: emerge round $round (${#atoms[@]} targets)"
        CONFIG_PROTECT_MASK="/etc/portage" emerge "${opts[@]}" "${excl[@]}" "${atoms[@]}" 2>&1 \
            | tee "$out" | grep --line-buffered -E '^>>> (Emerging|Installing) |^!!! |^ \* ERROR' | sed -u "s/^/    [$label] /"
        rc=${PIPESTATUS[0]}
        cat "$out" >> "$log"
        find "$ETC_P" -name '._cfg*' 2>/dev/null | while read -r f; do mv -f "$f" "$(dirname "$f")/$(basename "$f" | sed -E 's/^\._cfg[0-9]+_//')"; done
        if [ "$rc" -eq 0 ]; then rm -f "$out"; ok "$label: done"; return 0; fi

        mapfile -t failed < <(parse_failed "$out")
        if [ "${#failed[@]}" -eq 0 ]; then
            # nothing failed to build: dependency resolution problem (or fetch)
            if grep -qE "Couldn't download|Fetch failed|fetch failed" "$out"; then
                warn "$label: download problem, retrying in 2 minutes"; sleep 120; continue
            fi
            err "$label: emerge could not resolve dependencies (see $out)"
            grep -E '^!!! |^\(dependency required|^  [a-z0-9-]+/[a-z0-9]' "$out" | head -20 | sed 's/^/      /' >&2
            [ "${#atoms[@]}" -gt 1 ] && [ "$mode" != reinstall ] && { gi_emerge_isolate "$label" "$mode" "${atoms[@]}"; return $?; }
            return 1
        fi

        local progress=0 cpv pkg pv tier phase flog
        for cpv in "${failed[@]}"; do
            read -r pkg pv <<<"$(cpv_split "$cpv")"; tier="$(tier_of "$pkg" "$pv")"; tier="${tier:-hard}"
            phase="$(failed_phase "$cpv" "$out")"
            flog="$(save_failure_log "$cpv" "$tier")"
            if [ "$phase" = "fetch phase" ]; then warn "$pkg: download failed, will retry"; sleep 60; progress=1; continue; fi
            if is_oom "$flog" && ! grep -qx "$pkg $pv" "$GI_DIR/lowjobs" 2>/dev/null; then
                warn "$pkg ran out of memory: rebuilding with one job"; echo "$pkg $pv" >> "$GI_DIR/lowjobs"; set_tier "$pkg" "$pv" "$tier"; progress=1; continue
            fi
            case "$tier" in
                hard)  warn "$pkg-$pv failed with hardcore flags ($phase): retrying without LTO"; set_tier "$pkg" "$pv" nolto; progress=1 ;;
                nolto) warn "$pkg-$pv failed without LTO ($phase): retrying with safe -O2";      set_tier "$pkg" "$pv" safe;  progress=1 ;;
                safe)
                    if [ "$mode" = reinstall ]; then
                        warn "$pkg could not be rebuilt with any tier: keeping the working stage3 build (log: $flog)"
                        echo "NOT-REBUILT $pkg (stage3 build kept) log: $flog" >> "$GI_DIR/report.txt"
                        set_tier "$pkg" "$pv" skipped; excl+=(--exclude "$pkg"); progress=1; continue
                    fi
                    if [[ "$pkg" =~ $CRITICAL_RE ]]; then
                        err "$pkg failed even with safe flags and the system needs it. Log: $flog"; return 1
                    fi
                    warn "$pkg failed even with safe flags: skipping it (log: $flog)"
                    echo "SKIPPED $pkg ($label, $phase) log: $flog" >> "$GI_DIR/report.txt"
                    set_tier "$pkg" "$pv" skipped; excl+=(--exclude "$pkg"); progress=1 ;;
                skipped) ;;
            esac
        done
        if [ "$progress" -eq 0 ]; then
            [ "${#atoms[@]}" -gt 1 ] && [ "$mode" != reinstall ] && { gi_emerge_isolate "$label" "$mode" "${atoms[@]}"; return $?; }
            return 1
        fi
    done
}

# a group could not complete: install target by target, so one broken package only loses itself
gi_emerge_isolate() {
    local label="$1" mode="$2"; shift 2
    warn "$label: installing the remaining targets one by one to isolate the problem"
    local a rcall=0
    for a in "$@"; do
        if gi_emerge "$label-$(echo "$a" | tr '/' '_')" "$mode" "$a"; then continue; fi
        if [[ "$a" =~ $CRITICAL_RE ]]; then err "$a is required and could not be installed"; rcall=1; break; fi
        warn "$a could not be installed: skipped"
        echo "SKIPPED $a ($label: could not be resolved/built)" >> "$GI_DIR/report.txt"
    done
    return $rcall
}

# keep only atoms that exist in the tree today (packages get removed/renamed over time)
existing_atoms() {
    local a
    for a in "$@"; do
        if [ -n "$(portageq best_visible / ebuild "$a" 2>/dev/null)" ] || [ -n "$(portageq match / "$a" 2>/dev/null)" ]; then echo "$a"
        else warn "$a is no longer in Gentoo: skipped"; echo "MISSING $a (not in the Gentoo tree any more)" >> "$GI_DIR/report.txt"; fi
    done
}
group() {       # group LABEL atoms...  (installs whatever exists, with recovery)
    local label="$1"; shift
    mapfile -t _ok < <(existing_atoms "$@")
    [ "${#_ok[@]}" -eq 0 ] && return 0
    gi_emerge "$label" normal "${_ok[@]}"
}

# ---- chroot steps ------------------------------------------------------------------------------
c_sync() {
    src_profile
    emerge-webrsync || return 1
}
c_profile() {
    eselect profile set "$(profile_for "${GI_DESKTOP:-plasma}")" || return 1
    ok "profile: $(eselect profile show | tail -1 | xargs)"
}
c_makeconf_safe() { write_portage_files; write_makeconf safe; }

c_toolchain() {
    gi_emerge pillow oneshot dev-python/pillow || return 1
    gi_emerge essentials normal "${PKG_ESSENTIALS[@]}" || return 1
    # newest GCC
    local newest; newest="$(gcc-config -l | awk '{print $2}' | grep -E '^x86_64' | sort -V | tail -1)"
    [ -n "$newest" ] && gcc-config "$newest"
    env-update >/dev/null; src_profile
    ok "compiler: $(gcc --version | head -1)"
    # output format changed over time: 'CPU_FLAGS_X86: aes ...' (old) and '*/* CPU_FLAGS_X86: aes ...' (new)
    cpuid2cpuflags | sed 's/.*CPU_FLAGS_X86: *//' > "$GI_DIR/cpu_flags"
    ok "CPU_FLAGS_X86: $(cat "$GI_DIR/cpu_flags")"
}

c_makeconf_hard() {
    # enable only the hardcore flags this compiler really supports
    local t; t="$(mktemp -d)"; printf 'int main(void){return 0;}\n' > "$t/a.c"
    GI_HARD_FLAGS=""
    local f; for f in $HARD_FLAGS; do
        if gcc $GI_HARD_FLAGS $f -o "$t/a" "$t/a.c" >/dev/null 2>&1; then GI_HARD_FLAGS="$GI_HARD_FLAGS $f"; else warn "compiler rejects $f: left out"; fi
    done
    rm -rf "$t"; GI_HARD_FLAGS="${GI_HARD_FLAGS# }"
    write_makeconf hard
    ok "COMMON_FLAGS=\"$GI_HARD_FLAGS\""
}

c_pybits() {
    gi_emerge python-build normal dev-python/setuptools dev-python/gpep517 dev-python/installer dev-python/scikit-build-core || return 1
    gi_emerge pybind11 normal dev-python/pybind11 || return 1
    gi_emerge perl-gettext normal dev-perl/Locale-gettext || return 1
    perl-cleaner --all >> "$GI_DIR/logs/perl-cleaner.log" 2>&1 || warn "perl-cleaner reported problems (see logs)"
}

c_gitsync() {
    mkdir -p "$ETC_P/repos.conf"
    cat > "$ETC_P/repos.conf/gentoo.conf" <<'EOF'
[DEFAULT]
main-repo = gentoo

[gentoo]
location = /var/db/repos/gentoo
sync-type = git
sync-uri = https://github.com/gentoo-mirror/gentoo.git
auto-sync = yes
priority = -1000
EOF
    rm -rf /var/db/repos/gentoo
    local i; for i in 1 2 3; do emerge --sync >> "$GI_DIR/logs/sync.log" 2>&1 && return 0; warn "git sync failed (try $i/3)"; sleep 30; done
    return 1
}

c_buildtools() {
    gi_emerge w3m normal www-client/w3m || return 1
    gi_emerge man-pages oneshot sys-apps/man-pages || return 1
    gi_emerge libcrypt oneshot sys-libs/glibc sys-libs/libxcrypt virtual/libcrypt || return 1
}

c_world() {
    # everything from stage3 rebuilt once with the hardcore flags (guide: "Full system update")
    gi_emerge world-update normal @world || return 1
    # rebuild every installed package (same versions) with the hardcore flags; go and prebuilt -bin
    # packages are left alone (go ignores CFLAGS and needs itself to build, -bin are not compiled)
    [ -s "$GI_DIR/rebuild.start" ] || date +%s > "$GI_DIR/rebuild.start"
    mapfile -t inst < <(installed_rebuild_set)
    info "rebuilding ${#inst[@]} installed packages with the hardcore flags"
    gi_emerge world-rebuild reinstall "${inst[@]}" || return 1
    emerge --depclean >> "$GI_DIR/logs/depclean.log" 2>&1 || true
}

# installed packages (cat/pkg:slot) built before the hardcore rebuild started. Left out: go (ignores CFLAGS,
# needs itself to build), gcc (toolchain.eclass uses its own flags; just built with lto+graphite),
# prebuilt -bin, virtuals, accounts, keys.
installed_rebuild_set() {
    local start; start="$(cat "$GI_DIR/rebuild.start" 2>/dev/null || date +%s)"
    python3 - "$start" <<'PYEOF' | grep -vE '^(dev-lang/go|dev-lang/go-bootstrap|sys-devel/gcc|virtual/[^:]+|acct-(user|group)/[^:]+|sec-keys/[^:]+|[^:]+-bin):' | sort -u
import sys, portage
start = int(sys.argv[1])
vardb = portage.db[portage.root]["vartree"].dbapi
for cpv in vardb.cpv_all():
    slot, bt = vardb.aux_get(cpv, ["SLOT", "BUILD_TIME"])
    if int(bt or 0) < start:
        print("%s:%s" % (portage.cpv_getkey(cpv), slot.split("/")[0]))
PYEOF
}

c_devtools() { [ "$GI_ANDROID" = y ] || return 0; group devtools "${PKG_DEVTOOLS[@]}"; }

# NVIDIA open kernel module freeze fix (upstream PR #1542, issue #1540: btreeUnlink of a node that was never
# inserted -> RM lock spin -> whole desktop freezes, 620.70.06 .. 621.73.04 at least). Installed as a user patch
# scoped to ONE version, and only when it applies cleanly to that version's source, so an upstream fix or a
# changed file never breaks an emerge. Called before every nvidia-drivers build (install + gentoo-update).
nvidia_patches() {
    case "$HW_NVIDIA_GEN" in modern|blackwell) ;; *) return 0 ;; esac
    local best v dist tarball w pdir
    best=$(portageq best_visible / x11-drivers/nvidia-drivers 2>/dev/null) || return 0
    [ -n "$best" ] || return 0
    v=${best#x11-drivers/nvidia-drivers-}; v=${v%-r[0-9]*}
    pdir="$ETC_P/patches/x11-drivers/nvidia-drivers-$v"
    [ -f "$pdir/0001-pr1542-devmemorytable-unlink-only-if-inserted.patch" ] && return 0
    emerge --fetchonly --quiet "=$best" >> "$GI_DIR/logs/nvidia-patch.log" 2>&1 || { warn "nvidia patch: fetch failed, building without it"; return 0; }
    dist=$(portageq distdir); tarball="$dist/NVIDIA-kernel-module-source-$v.tar.xz"
    [ -f "$tarball" ] || { warn "nvidia patch: no kernel-module-source for $v, building without it"; return 0; }
    w=$(mktemp -d /var/tmp/gi-nvpatch.XXXXXX)
    mkdir -p "$w/p"
    cat > "$w/p/0001-pr1542-devmemorytable-unlink-only-if-inserted.patch" <<'EOF'
https://github.com/NVIDIA/open-gpu-kernel-modules/pull/1542 (paths rebased onto the ebuild's work dir)
--- a/kernel-module-source/src/nvidia/src/kernel/rmapi/mapping_list.c
+++ b/kernel-module-source/src/nvidia/src/kernel/rmapi/mapping_list.c
@@ -175,6 +175,7 @@ intermapRegisterDmaMapping
     NV_STATUS             rmStatus = NV_OK;
     PNODE                 pNode;
     NvU64 alignment = 0;
+    NvBool                bDevMemoryTableNodeInserted = NV_FALSE;
 
     //
     // OS46_FLAGS_DMA_UNICAST_REUSE_ALLOC asked for one more mapping of a VA that
@@ -255,6 +256,7 @@ intermapRegisterDmaMapping
         pVirtualMemory->devMemoryTableNode.Data = pVirtualMemory;
 
         NV_ASSERT_OK_OR_RETURN(btreeInsert(&pVirtualMemory->devMemoryTableNode, &pDevice->DevMemoryTable));
+        bDevMemoryTableNodeInserted = NV_TRUE;
     }
 
     // register the 'dmaOffset' list itself
@@ -265,7 +267,10 @@ intermapRegisterDmaMapping
                   "Failed to insert new mapping node for range 0x%llX-0x%llX!\n",
                   pNode->keyStart, pNode->keyEnd);
         DBG_BREAKPOINT();
-        btreeUnlink(&pVirtualMemory->devMemoryTableNode, &pDevice->DevMemoryTable);
+        if (bDevMemoryTableNodeInserted)
+        {
+            btreeUnlink(&pVirtualMemory->devMemoryTableNode, &pDevice->DevMemoryTable);
+        }
         portMemFree(pNode);
         return rmStatus;
     }
EOF
    if ( cd "$w" && tar xJf "$tarball" "NVIDIA-kernel-module-source-$v/src/nvidia/src/kernel/rmapi/mapping_list.c" \
         && mv "NVIDIA-kernel-module-source-$v" kernel-module-source \
         && patch -p1 --dry-run -s < p/0001-pr1542-devmemorytable-unlink-only-if-inserted.patch ) >> "$GI_DIR/logs/nvidia-patch.log" 2>&1; then
        mkdir -p "$pdir"; cp "$w/p/"*.patch "$pdir/"
        ok "nvidia $v: freeze fix (PR #1542) will be applied"
    else
        warn "nvidia $v: freeze fix (PR #1542) does not apply (fixed upstream or code changed), skipped"
    fi
    rm -rf "$w"
}

c_kernel() {
    mkdir -p /etc/dracut.conf.d /etc/kernel/config.d
    cat > /etc/dracut.conf.d/00-gentoo.conf <<'EOF'
# Generic initramfs (boots on any hardware), GRUB + separate initramfs, OpenRC
i18n_vars="/etc/conf.d/keymaps:KEYMAP /etc/conf.d/consolefont:CONSOLEFONT-FONT,CONSOLETRANSLATION-FONT_MAP"
hostonly="no"
uefi="no"
omit_dracutmodules+=" systemd systemd-networkd "
compress="zstd"
EOF
    # nvidia-drivers: keep nouveau out of the initramfs, else it binds the GPU before the
    # /etc/modprobe.d blacklist is read (seen on first boot 2026-12-12: nvidia "already bound to nouveau")
    if [ "$HW_GPU_NVIDIA" = y ] && [ "$HW_NVIDIA_GEN" != nouveau ]; then
        printf '# nvidia-drivers in use: nouveau must not load from the initramfs\nomit_drivers+=" nouveau "\n' \
            > /etc/dracut.conf.d/20-no-nouveau.conf
    fi
    # kernel built for THIS cpu (Linux >= 6.16: X86_NATIVE_CPU passes -march=native)
    printf 'CONFIG_X86_NATIVE_CPU=y\n' > /etc/kernel/config.d/90-native-cpu.config
    local cmd="quiet splash"
    [ "$HW_GPU_NVIDIA" = y ] && [ "$HW_NVIDIA_GEN" != nouveau ] && cmd+=" nvidia-drm.modeset=1 nvidia-drm.fbdev=1"
    mkdir -p /etc/default
    [ -f /etc/default/grub ] || touch /etc/default/grub
    sed -i '/^GRUB_CMDLINE_LINUX_DEFAULT=/d;/^GRUB_DISABLE_OS_PROBER=/d;/^GRUB_DISTRIBUTOR=/d' /etc/default/grub
    printf 'GRUB_DISTRIBUTOR="Gentoo"\nGRUB_CMDLINE_LINUX_DEFAULT="%s"\nGRUB_DISABLE_OS_PROBER=false\n' "$cmd" >> /etc/default/grub

    local -a fw=("${PKG_FIRMWARE[@]}")
    [ "$HW_CPU_VENDOR" = intel ] && fw+=(sys-firmware/intel-microcode)
    gi_emerge firmware normal "${fw[@]}" || return 1
    gi_emerge grub normal sys-boot/grub sys-boot/os-prober || return 1
    if [ "$HW_FIRMWARE" = uefi ]; then
        mkdir -p /efi/EFI/Gentoo
        grub-install --target=x86_64-efi --efi-directory=/efi --bootloader-id=Gentoo >> "$GI_DIR/logs/grub.log" 2>&1 \
            || warn "grub-install could not write an EFI boot entry (firmware NVRAM); using the fallback path"
        # fallback path EFI/BOOT/BOOTX64.EFI: boots even when the firmware forgets/ignores NVRAM entries
        grub-install --target=x86_64-efi --efi-directory=/efi --removable >> "$GI_DIR/logs/grub.log" 2>&1 || return 1
    else
        grub-install --target=i386-pc "$GI_DISK" >> "$GI_DIR/logs/grub.log" 2>&1 || return 1
    fi
    gi_emerge kernel normal sys-kernel/gentoo-kernel || return 1
    # out-of-tree modules build against /usr/src/linux: point it at the kernel just built
    local ksrc kver
    ksrc=$(ls -d /usr/src/linux-*-gentoo-dist 2>/dev/null | sort -V | tail -1)
    [ -n "$ksrc" ] && [ -f "$ksrc/.config" ] || { err "gentoo-kernel sources not found in /usr/src"; return 1; }
    eselect kernel set "$(basename "$ksrc")" >> "$GI_DIR/logs/grub.log" 2>&1 || ln -sfn "$(basename "$ksrc")" /usr/src/linux
    kver=${ksrc#/usr/src/linux-}
    if [ "$HW_GPU_NVIDIA" = y ] && [ "$HW_NVIDIA_GEN" != nouveau ]; then
        nvidia_patches
        gi_emerge nvidia normal x11-drivers/nvidia-drivers || return 1
        ls "/lib/modules/$kver/video/nvidia.ko"* >/dev/null 2>&1 \
            || { err "nvidia.ko was not built for kernel $kver"; return 1; }
        ok "nvidia module built for $kver"
    fi
    grub-mkconfig -o /boot/grub/grub.cfg >> "$GI_DIR/logs/grub.log" 2>&1 || return 1
    ls /boot/vmlinuz-* >/dev/null 2>&1 && ls /boot/initramfs-* >/dev/null 2>&1 || { err "no kernel/initramfs in /boot"; return 1; }
    ok "kernel: $(ls /boot/vmlinuz-* | xargs -n1 basename | tr '\n' ' ')"
}

c_sysconfig() {
    echo "$GI_HOSTNAME" > /etc/hostname
    echo "hostname=\"$GI_HOSTNAME\"" > /etc/conf.d/hostname
    sed -i "/^127\.0\.0\.1[[:space:]]/c\\127.0.0.1\t$GI_HOSTNAME localhost" /etc/hosts
    grep -q "^127.0.0.1" /etc/hosts || printf '127.0.0.1\t%s localhost\n' "$GI_HOSTNAME" >> /etc/hosts
    echo "$GI_TIMEZONE" > /etc/timezone
    ln -sf "../usr/share/zoneinfo/$GI_TIMEZONE" /etc/localtime
    local charset="${GI_LOCALE#*.}"; [ "$charset" = "$GI_LOCALE" ] && charset=UTF-8
    {
        echo "en_US.UTF-8 UTF-8"; echo "en_GB.UTF-8 UTF-8"
        echo "$GI_LOCALE $charset"
    } | awk '!s[$0]++' > /etc/locale.gen
    locale-gen >> "$GI_DIR/logs/locale.log" 2>&1 || return 1
    local sel; sel="$(echo "$GI_LOCALE" | sed -E 's/UTF-8$/utf8/I')"
    eselect locale set "$sel" >/dev/null 2>&1 || eselect locale set en_US.utf8 >/dev/null
    env-update >/dev/null; src_profile
    sed -i "s/^keymap=.*/keymap=\"$GI_KEYMAP\"/" /etc/conf.d/keymaps
    grep -q '^rc_parallel="YES"' /etc/rc.conf || echo 'rc_parallel="YES"' >> /etc/rc.conf
    usermod -p "$GI_ROOT_HASH" root || return 1
}

c_mtp() { group mtp "${PKG_MTP[@]}"; }

c_desktop() {
    local -n de_list="PKG_DE_${GI_DESKTOP^^}"
    local -a pk=("${PKG_GUI_COMMON[@]}" "${de_list[@]}")
    [ "$HW_GPU_AMD" = y ] && pk+=(media-libs/amdgpu-pro-vulkan)
    group desktop "${pk[@]}"
}
c_admin()      { group admin "${PKG_ADMIN[@]}"; }
c_net()        { group network "${PKG_NET[@]}"; }
c_audio()      { group audio "${PKG_AUDIO[@]}"; }
c_graphics()   { local -a g=("${PKG_GRAPHICS[@]}"); [ "$HW_GPU_INTEL" = y ] && g+=(media-libs/libva-intel-driver media-libs/libva-intel-media-driver); group graphics "${g[@]}"; }
c_cli()        { group cli "${PKG_CLI[@]}"; }
c_dev()        { group dev "${PKG_DEV[@]}"; }
c_print()      { group printing "${PKG_PRINT[@]}"; }
c_power()      { group power "${PKG_POWER[@]}"; }
c_zsh()        { group zsh "${PKG_ZSH[@]}"; }
c_multimedia() { group multimedia "${PKG_MULTIMEDIA[@]}"; }
c_extras()     { group extras "${PKG_EXTRAS[@]}"; }

c_swapzram() {
    group zram sys-block/zram-init || return 1
    local zmb=$(( HW_RAM_GB * 1024 )); [ "$zmb" -gt 32768 ] && zmb=32768
    cat > /etc/conf.d/zram-init <<EOF
# zram swap (compressed RAM), higher priority than the swap file
load_on_start="yes"
unload_on_stop="no"
num_devices="1"
type0="swap"
flag0="100"
size0=$zmb
algo0="lz4"
labl0="zram_swap"
EOF
    local minfree=$(( HW_RAM_GB * 1024 * 1024 / 64 )); [ "$minfree" -gt 1048576 ] && minfree=1048576; [ "$minfree" -lt 65536 ] && minfree=65536
    cat > /etc/sysctl.d/99-build-swap.conf <<EOF
vm.swappiness=100
vm.page-cluster=0
vm.dirty_bytes=1073741824
vm.dirty_background_bytes=268435456
vm.dirty_expire_centisecs=1500
vm.dirty_writeback_centisecs=100
vm.vfs_cache_pressure=200
vm.overcommit_memory=1
vm.overcommit_ratio=150
vm.zone_reclaim_mode=0
vm.min_free_kbytes=$minfree
EOF
}

c_android() {
    [ "$GI_ANDROID" = y ] || return 0
    mkdir -p /etc/local.d
    cat > /etc/local.d/soong.start <<'EOF'
#!/bin/sh
# Create Soong tmpfs mountpoint on every boot (OpenRC)
mkdir -p /tmp/soong
chmod 1777 /tmp/soong
EOF
    chmod +x /etc/local.d/soong.start
}

write_zshrc() {     # write_zshrc FILE
    cat > "$1" <<'EOF'
# zsh: completion, history, plugins (installed by gentoo-autoinstall)
autoload -Uz compinit && compinit
HISTFILE=~/.zsh_history HISTSIZE=10000 SAVEHIST=10000
setopt hist_ignore_dups share_history
for f in /usr/share/zsh/site-functions/zsh-autosuggestions.zsh \
         /usr/share/zsh/site-contrib/zsh-autosuggestions/zsh-autosuggestions.zsh \
         /usr/share/zsh/site-functions/zsh-syntax-highlighting.zsh \
         /usr/share/zsh/site-contrib/zsh-syntax-highlighting/zsh-syntax-highlighting.zsh; do
    [ -f "$f" ] && source "$f"
done
command -v starship >/dev/null && eval "$(starship init zsh)"
[[ -o interactive && -t 1 ]] && command -v fastfetch >/dev/null && fastfetch   # system info at every new terminal
EOF
}

c_user() {
    local g groups=""
    for g in sys adm wheel uucp audio video usb users lpadmin android portage plugdev gamemode pipewire libreoffice partimag input render kvm; do
        getent group "$g" >/dev/null && groups+="${groups:+,}$g"
    done
    local sh=/bin/bash; [ -x /bin/zsh ] && sh=/bin/zsh
    if ! id "$GI_USER" >/dev/null 2>&1; then useradd -m -G "$groups" -s "$sh" "$GI_USER" || return 1
    else usermod -a -G "$groups" -s "$sh" "$GI_USER"; fi
    usermod -p "$GI_USER_HASH" "$GI_USER" || return 1
    mkdir -p /etc/sudoers.d
    echo "%wheel ALL=(ALL:ALL) ALL" > /etc/sudoers.d/10-wheel; chmod 440 /etc/sudoers.d/10-wheel
    visudo -cf /etc/sudoers.d/10-wheel >/dev/null || { rm -f /etc/sudoers.d/10-wheel; return 1; }
    if [ "$sh" = /bin/zsh ]; then
        # zsh-autosuggestions is not packaged in Gentoo: same source as the guide (GitHub)
        [ -d /usr/share/zsh/site-contrib/zsh-autosuggestions ] || git clone -q --depth 1 \
            https://github.com/zsh-users/zsh-autosuggestions /usr/share/zsh/site-contrib/zsh-autosuggestions \
            || warn "could not clone zsh-autosuggestions (no problem, zsh works without it)"
        usermod -s /bin/zsh root
        write_zshrc "/home/$GI_USER/.zshrc"; write_zshrc /root/.zshrc
        write_starship "/home/$GI_USER"; write_starship /root
    fi
    chown -R "$GI_USER:$GI_USER" "/home/$GI_USER"; chmod 700 "/home/$GI_USER"
}

# ---- optional themes ------------------------------------------------------------------------
# Packaged themes come from Gentoo (updated by emerge). GitHub themes are cloned to $GI_DIR/themes and
# installed with their own installer; gentoo-update pulls them and reinstalls when they changed.
# A theme never stops the install: any failure is a warning and the desktop keeps its own look.
theme_ids_for() { case "$1" in plasma) echo "orchis whitesur" ;; *) echo "orchis whitesur nordic arc dracula" ;; esac; }
theme_desc() {
    case "$1" in
        orchis)   echo "Orchis   - clean Material look, Tela icons" ;;
        whitesur) echo "WhiteSur - macOS look, WhiteSur icons" ;;
        nordic)   echo "Nordic   - dark, cool Nord colours, Papirus icons" ;;
        arc)      echo "Arc Dark - classic flat look, Papirus icons" ;;
        dracula)  echo "Dracula  - dark purple, Papirus icons" ;;
    esac
}
theme_url() {   # theme_url ID DESKTOP  (preview page with screenshots)
    case "$1:$2" in
        orchis:plasma)   echo https://github.com/vinceliuice/Orchis-kde ;;
        orchis:*)        echo https://github.com/vinceliuice/Orchis-theme ;;
        whitesur:plasma) echo https://github.com/vinceliuice/WhiteSur-kde ;;
        whitesur:*)      echo https://github.com/vinceliuice/WhiteSur-gtk-theme ;;
        nordic:*)        echo https://github.com/EliverLara/Nordic ;;
        arc:*)           echo https://github.com/jnsh/arc-theme ;;
        dracula:*)       echo https://github.com/dracula/gtk ;;
    esac
}
theme_pkgs() {  # Gentoo packages of a theme
    case "$1" in
        orchis) echo x11-themes/tela-icon-theme ;;
        nordic|dracula) echo x11-themes/papirus-icon-theme ;;
        arc) echo "x11-themes/arc-theme x11-themes/papirus-icon-theme" ;;
    esac
}
theme_repos() { # GitHub repos of a theme for a desktop
    case "$1:$2" in
        orchis:plasma)   echo vinceliuice/Orchis-kde ;;
        orchis:*)        echo vinceliuice/Orchis-theme ;;
        whitesur:plasma) echo "vinceliuice/WhiteSur-kde vinceliuice/WhiteSur-icon-theme" ;;
        whitesur:*)      echo "vinceliuice/WhiteSur-gtk-theme vinceliuice/WhiteSur-icon-theme" ;;
        nordic:*)        echo EliverLara/Nordic ;;
        dracula:*)       echo dracula/gtk ;;
    esac
}
theme_names() { # "GTK-THEME ICON-THEME PLASMA-LOOK-AND-FEEL" made default
    case "$1" in
        orchis)   echo "Orchis-Dark Tela-dark com.github.vinceliuice.Orchis-dark" ;;
        whitesur) echo "WhiteSur-Dark WhiteSur-dark com.github.vinceliuice.WhiteSur-dark" ;;
        nordic)   echo "Nordic Papirus-Dark -" ;;
        arc)      echo "Arc-Dark Papirus-Dark -" ;;
        dracula)  echo "Dracula Papirus-Dark -" ;;
    esac
}

theme_repo_install() {  # theme_repo_install owner/repo DIR   (runs the theme's own installer, as root, no prompts)
    local r="$1" d="$2" t
    case "$r" in
        vinceliuice/Orchis-theme)        (cd "$d" && ./install.sh -d /usr/share/themes) ;;
        vinceliuice/WhiteSur-gtk-theme)  (cd "$d" && ./install.sh -d /usr/share/themes --silent-mode) ;;
        vinceliuice/WhiteSur-icon-theme) (cd "$d" && ./install.sh -d /usr/share/icons) ;;
        vinceliuice/Orchis-kde|vinceliuice/WhiteSur-kde) (cd "$d" && ./install.sh) ;;
        EliverLara/Nordic|dracula/gtk)   # plain theme folders: copy the theme parts only
            t=/usr/share/themes/Nordic; [ "$r" = dracula/gtk ] && t=/usr/share/themes/Dracula
            rm -rf "$t.new"; mkdir -p "$t.new" || return 1
            local x; for x in index.theme assets gtk-2.0 gtk-3.0 gtk-3.20 gtk-4.0 metacity-1 xfwm4 gnome-shell cinnamon; do
                [ -e "$d/$x" ] && cp -a "$d/$x" "$t.new/"
            done
            [ -f "$t.new/index.theme" ] || return 1
            rm -rf "$t"; mv "$t.new" "$t" ;;
        *) return 1 ;;
    esac
}

theme_refresh() {   # theme_refresh [force]: clone/pull the GitHub parts of the chosen theme, (re)install what changed
    local force="${1:-}" r d head mark rc=0
    [ "${GI_THEME:-none}" = none ] && return 0
    command -v git >/dev/null || { warn "theme: git missing"; return 1; }
    mkdir -p "$GI_DIR/themes"
    for r in $(theme_repos "$GI_THEME" "$GI_DESKTOP"); do
        d="$GI_DIR/themes/${r//\//_}"
        if [ -d "$d/.git" ]; then
            timeout 300 git -C "$d" fetch -q --depth 1 origin && git -C "$d" reset -q --hard FETCH_HEAD \
                || { warn "theme: could not update $r (keeping the installed version)"; rc=1; continue; }
        else
            rm -rf "$d"; timeout 300 git clone -q --depth 1 "https://github.com/$r" "$d" \
                || { warn "theme: could not download $r"; rc=1; continue; }
        fi
        head="$(git -C "$d" rev-parse HEAD)"; mark="$(cat "$d.installed" 2>/dev/null)"
        if [ "$head" != "$mark" ] || [ "$force" = force ]; then
            if timeout 900 bash -c "$(declare -f theme_repo_install); theme_repo_install '$r' '$d'" </dev/null >> "$GI_DIR/logs/themes.log" 2>&1; then
                echo "$head" > "$d.installed"; ok "theme: $r installed (${head:0:7})"
            else
                warn "theme: the installer of $r failed (see $GI_DIR/logs/themes.log)"; rc=1
            fi
        fi
    done
    return $rc
}

theme_apply() {     # make the theme the default look of the chosen desktop (the user can still change it)
    local gtk icon lnf h="/home/$GI_USER" sd=/usr/share/glib-2.0/schemas
    read -r gtk icon lnf <<<"$(theme_names "$GI_THEME")"
    [ -d "/usr/share/themes/$gtk" ] || [ "$GI_DESKTOP" = plasma ] || { warn "theme: $gtk is not installed, keeping the default look"; return 1; }
    has_schema() { grep -qs "id=\"$1\"" "$sd"/*.gschema.xml; }
    {
        if has_schema org.gnome.desktop.interface; then printf '[org.gnome.desktop.interface]\ngtk-theme=\x27%s\x27\nicon-theme=\x27%s\x27\n\n' "$gtk" "$icon"; fi
        if has_schema org.gnome.desktop.wm.preferences; then printf '[org.gnome.desktop.wm.preferences]\ntheme=\x27%s\x27\n\n' "$gtk"; fi
        if has_schema org.mate.interface; then printf '[org.mate.interface]\ngtk-theme=\x27%s\x27\nicon-theme=\x27%s\x27\n\n' "$gtk" "$icon"; fi
        if has_schema org.mate.Marco.general; then printf '[org.mate.Marco.general]\ntheme=\x27%s\x27\n\n' "$gtk"; fi
    } > "$sd/99_gentoo-autoinstall.gschema.override"
    [ -s "$sd/99_gentoo-autoinstall.gschema.override" ] || rm -f "$sd/99_gentoo-autoinstall.gschema.override"
    glib-compile-schemas "$sd" >> "$GI_DIR/logs/themes.log" 2>&1 || warn "theme: glib-compile-schemas reported a problem"
    mkdir -p "$h/.config/gtk-3.0"
    printf '[Settings]\ngtk-theme-name=%s\ngtk-icon-theme-name=%s\n' "$gtk" "$icon" > "$h/.config/gtk-3.0/settings.ini"
    case "$GI_DESKTOP" in
        xfce)
            local x="$h/.config/xfce4/xfconf/xfce-perchannel-xml"; mkdir -p "$x"
            printf '<?xml version="1.0" encoding="UTF-8"?>\n<channel name="xsettings" version="1.0">\n  <property name="Net" type="empty">\n    <property name="ThemeName" type="string" value="%s"/>\n    <property name="IconThemeName" type="string" value="%s"/>\n  </property>\n</channel>\n' "$gtk" "$icon" > "$x/xsettings.xml"
            [ -d "/usr/share/themes/$gtk/xfwm4" ] && printf '<?xml version="1.0" encoding="UTF-8"?>\n<channel name="xfwm4" version="1.0">\n  <property name="general" type="empty">\n    <property name="theme" type="string" value="%s"/>\n  </property>\n</channel>\n' "$gtk" > "$x/xfwm4.xml" ;;
        plasma)
            # Plasma applies a global theme from inside the session: do it once at the first login
            mkdir -p "$h/.config/autostart" /usr/local/libexec
            cat > /usr/local/libexec/gi-apply-plasma-theme <<EOF
#!/bin/sh
plasma-apply-lookandfeel -a '$lnf' && kwriteconfig6 --file kdeglobals --group Icons --key Theme '$icon'
rm -f "\$HOME/.config/autostart/gi-apply-theme.desktop"
EOF
            chmod 755 /usr/local/libexec/gi-apply-plasma-theme
            printf '[Desktop Entry]\nType=Application\nName=Apply theme once\nExec=/usr/local/libexec/gi-apply-plasma-theme\nX-KDE-autostart-phase=2\n' > "$h/.config/autostart/gi-apply-theme.desktop" ;;
    esac
    chown -R "$GI_USER:$GI_USER" "$h/.config"
    ok "theme: $GI_THEME is the default look ($gtk, $icon icons)"
    return 0
}

c_ccache() {     # one shared ccache for every build of the user (host shells + rootless podman); emerge stays without it
    local home="/home/$GI_USER" w="" d
    for d in /usr/lib/ccache/bin /usr/lib64/ccache /usr/lib/ccache; do [ -x "$d/gcc" ] && { w=$d; break; }; done
    [ -n "$w" ] || { warn "ccache: no compiler wrappers found, skipped"; return 0; }
    # every login shell of a normal user (bash, zsh, the desktop session) gets the wrappers first in PATH;
    # root is left alone and portage builds its own PATH anyway
    cat > /etc/profile.d/ccache.sh <<EOF
# gi: ccache compiler wrappers first in PATH for normal users
if [ "\$(id -u)" -ne 0 ]; then case ":\$PATH:" in *":$w:"*) ;; *) PATH="$w:\$PATH"; export PATH ;; esac; fi
EOF
    # size: 15% of the home filesystem, between 5G and 150G; reflink results only where the fs can clone
    local fsg fst max clone=false
    fsg=$(df -B1G --output=size "$home" 2>/dev/null | tail -1 | tr -d ' '); [[ "$fsg" =~ ^[0-9]+$ ]] || fsg=100
    max=$(( fsg * 15 / 100 )); [ "$max" -lt 5 ] && max=5; [ "$max" -gt 150 ] && max=150
    fst=$(stat -f -c %T "$home" 2>/dev/null); case "$fst" in btrfs|xfs) clone=true ;; esac
    mkdir -p "$home/.cache/ccache" "$home/.config/ccache"
    cat > "$home/.cache/ccache/ccache.conf" <<EOF
# gi: one shared ccache for every build of $GI_USER (host + podman containers)
max_size = ${max}G
# $fst: store/fetch results by reflink (implies no ccache compression; btrfs compresses itself)
file_clone = $clone
# build trees that rebuild their own cross toolchain (OpenWrt...): match compilers by version+configure line
compiler_check = %compiler% -v
hash_dir = false
base_dir = $home
absolute_paths_in_stderr = true
sloppiness = include_file_mtime,include_file_ctime,locale
EOF
    ln -sfn "$home/.cache/ccache/ccache.conf" "$home/.config/ccache/ccache.conf"
    # rootless podman (if installed): same cache in every container, OpenWrt trees via /work/.ccache
    local cc="$home/.config/containers/containers.conf"
    if command -v podman >/dev/null 2>&1; then
        if [ ! -e "$cc" ] || grep -q '^# gi: ccache' "$cc"; then
            mkdir -p "${cc%/*}"
            printf '# gi: ccache in every rootless container\n[containers]\nenv = ["CCACHE_DIR=/ccache", "CONFIG_CCACHE=y"]\nvolumes = ["%s:/ccache:z", "%s:/work/.ccache:z"]\n' \
                "$home/.cache/ccache" "$home/.cache/ccache" > "$cc"
        else warn "ccache: $cc exists and is not ours, containers left as they are"; fi
    fi
    chown -R "$GI_USER:$GI_USER" "$home/.cache" "$home/.config"
    su - "$GI_USER" -c 'ccache -p >/dev/null' || { warn "ccache: config rejected by ccache"; return 1; }
    ok "ccache: wrappers $w, max ${max}G, file_clone=$clone ($fst)"
}

c_themes() {
    [ "${GI_THEME:-none}" = none ] && return 0
    local -a pk; read -r -a pk <<<"$(theme_pkgs "$GI_THEME") dev-vcs/git dev-lang/sassc"
    group themes "${pk[@]}" || warn "theme: some theme packages failed"
    theme_refresh force || warn "theme: part of the theme could not be installed"
    theme_apply || true
    return 0
}

dm_for() { case "$1" in plasma) echo sddm ;; gnome) echo gdm ;; xfce|mate) echo lightdm ;; labwc) echo greetd ;; esac; }

c_login() {     # login screen of the chosen desktop (+ autologin), started by the display-manager service
    local dm; dm="$(dm_for "$GI_DESKTOP")"
    [ -f /etc/conf.d/display-manager ] && sed -i "s/^DISPLAYMANAGER=.*/DISPLAYMANAGER=\"$dm\"/" /etc/conf.d/display-manager
    grep -q "^DISPLAYMANAGER=\"$dm\"" /etc/conf.d/display-manager 2>/dev/null || echo "DISPLAYMANAGER=\"$dm\"" >> /etc/conf.d/display-manager
    case "$GI_DESKTOP" in
        plasma)
            mkdir -p /etc/sddm.conf.d
            {
                if [ "$GI_AUTOLOGIN" = y ]; then printf '[Autologin]\nUser=%s\nSession=plasma\nRelogin=false\n\n' "$GI_USER"; fi
                printf '[General]\nHaltCommand=\nRebootCommand=\n\n[Theme]\nCurrent=breeze\n\n[Users]\nMaximumUid=60000\nMinimumUid=1000\n'
            } > /etc/sddm.conf.d/kde_settings.conf
            chmod 644 /etc/sddm.conf.d/kde_settings.conf ;;
        gnome)
            mkdir -p /etc/gdm
            {
                printf '[daemon]\n'
                if [ "$GI_AUTOLOGIN" = y ]; then printf 'AutomaticLoginEnable=True\nAutomaticLogin=%s\n' "$GI_USER"; fi
                printf '\n[security]\n\n[xdmcp]\n\n[chooser]\n\n[debug]\n'
            } > /etc/gdm/custom.conf ;;
        xfce|mate)
            local sess=xfce; [ "$GI_DESKTOP" = mate ] && sess=mate
            mkdir -p /etc/lightdm/lightdm.conf.d
            {
                printf '[Seat:*]\ngreeter-session=lightdm-gtk-greeter\nuser-session=%s\n' "$sess"
                if [ "$GI_AUTOLOGIN" = y ]; then printf 'autologin-user=%s\nautologin-session=%s\n' "$GI_USER" "$sess"; fi
            } > /etc/lightdm/lightdm.conf.d/50-gentoo-autoinstall.conf ;;
        labwc)
            mkdir -p /etc/greetd
            {
                printf '[terminal]\nvt = 7\n\n[default_session]\n'
                printf 'command = "tuigreet --time --asterisks --cmd \x27dbus-run-session labwc\x27"\nuser = "greetd"\n'
                if [ "$GI_AUTOLOGIN" = y ]; then printf '\n[initial_session]\ncommand = "dbus-run-session labwc"\nuser = "%s"\n' "$GI_USER"; fi
            } > /etc/greetd/config.toml
            write_labwc_config "/home/$GI_USER" ;;
    esac
    mkdir -p /etc/NetworkManager/conf.d
    printf '[connection]\nwifi.powersave = 2\n' > /etc/NetworkManager/conf.d/wifi-powersave.conf
    [ "$HW_WIFI_INTEL" = y ] && echo "options iwlwifi enable_ini=0" > /etc/modprobe.d/iwlwifi.conf
    return 0
}

write_labwc_config() {  # write_labwc_config HOME: a ready desktop on first login (panel, launcher, applets, keys)
    local h="$1" c="$1/.config"
    mkdir -p "$c/labwc" "$c/waybar" "$h/Pictures"
    cat > "$c/labwc/autostart" <<'EOF'
# started by labwc at login
waybar >/dev/null 2>&1 &
mako >/dev/null 2>&1 &
swaybg -c '#2e3440' >/dev/null 2>&1 &
nm-applet --indicator >/dev/null 2>&1 &
blueman-applet >/dev/null 2>&1 &
for a in /usr/libexec/polkit-gnome-authentication-agent-1 /usr/lib*/polkit-gnome/polkit-gnome-authentication-agent-1; do
    [ -x "$a" ] && { "$a" >/dev/null 2>&1 & break; }
done
swayidle -w timeout 600 'swaylock -f -c 1e1e2e' before-sleep 'swaylock -f -c 1e1e2e' >/dev/null 2>&1 &
EOF
    {
        echo "MOZ_ENABLE_WAYLAND=1"
        echo "QT_QPA_PLATFORM=wayland;xcb"
        [ "$HW_GPU_NVIDIA" = y ] && echo "WLR_NO_HARDWARE_CURSORS=1"
    } > "$c/labwc/environment"
    cat > "$c/labwc/rc.xml" <<'EOF'
<?xml version="1.0"?>
<labwc_config>
  <theme><cornerRadius>8</cornerRadius><font name="sans" size="10" /></theme>
  <keyboard>
    <default />
    <keybind key="W-Return"><action name="Execute" command="foot" /></keybind>
    <keybind key="W-d"><action name="Execute" command="wofi --show drun" /></keybind>
    <keybind key="W-e"><action name="Execute" command="thunar" /></keybind>
    <keybind key="W-l"><action name="Execute" command="swaylock -f -c 1e1e2e" /></keybind>
    <keybind key="W-q"><action name="Close" /></keybind>
    <keybind key="W-Up"><action name="ToggleMaximize" /></keybind>
    <keybind key="Print"><action name="Execute" command="sh -c 'grim ~/Pictures/screenshot-$(date +%F-%H%M%S).png'" /></keybind>
    <keybind key="S-Print"><action name="Execute" command="sh -c 'grim -g &quot;$(slurp)&quot; ~/Pictures/screenshot-$(date +%F-%H%M%S).png'" /></keybind>
    <keybind key="XF86AudioRaiseVolume"><action name="Execute" command="wpctl set-volume -l 1.5 @DEFAULT_AUDIO_SINK@ 5%+" /></keybind>
    <keybind key="XF86AudioLowerVolume"><action name="Execute" command="wpctl set-volume @DEFAULT_AUDIO_SINK@ 5%-" /></keybind>
    <keybind key="XF86AudioMute"><action name="Execute" command="wpctl set-mute @DEFAULT_AUDIO_SINK@ toggle" /></keybind>
  </keyboard>
</labwc_config>
EOF
    cat > "$c/labwc/menu.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_menu>
  <menu id="root-menu" label="">
    <item label="Applications"><action name="Execute" command="wofi --show drun" /></item>
    <item label="Terminal"><action name="Execute" command="foot" /></item>
    <item label="Files"><action name="Execute" command="thunar" /></item>
    <item label="Volume"><action name="Execute" command="pavucontrol" /></item>
    <separator />
    <item label="Reload config"><action name="Reconfigure" /></item>
    <item label="Lock"><action name="Execute" command="swaylock -f -c 1e1e2e" /></item>
    <item label="Log out"><action name="Exit" /></item>
    <item label="Reboot"><action name="Execute" command="loginctl reboot" /></item>
    <item label="Power off"><action name="Execute" command="loginctl poweroff" /></item>
  </menu>
</openbox_menu>
EOF
    cat > "$c/waybar/config.jsonc" <<'EOF'
{
  "layer": "top", "position": "top", "height": 30,
  "modules-left": ["custom/apps", "wlr/taskbar"],
  "modules-center": ["clock"],
  "modules-right": ["pulseaudio", "network", "battery", "tray"],
  "custom/apps": { "format": " Apps ", "on-click": "wofi --show drun", "tooltip": false },
  "wlr/taskbar": { "on-click": "activate", "on-click-middle": "close", "icon-size": 18 },
  "clock": { "format": "{:%a %d %b  %H:%M}" },
  "pulseaudio": { "format": "vol {volume}%", "format-muted": "muted", "on-click": "pavucontrol" },
  "network": { "format-wifi": "wifi {signalStrength}%", "format-ethernet": "wired", "format-disconnected": "offline",
               "on-click": "nm-connection-editor" },
  "battery": { "format": "bat {capacity}%" },
  "tray": { "spacing": 8 }
}
EOF
    cat > "$c/waybar/style.css" <<'EOF'
* { font-family: sans-serif; font-size: 13px; border: none; border-radius: 0; min-height: 0; }
window#waybar { background: rgba(30, 30, 46, 0.92); color: #cdd6f4; }
#custom-apps { background: #89b4fa; color: #1e1e2e; padding: 0 10px; font-weight: bold; }
#taskbar button { padding: 0 6px; color: #cdd6f4; }
#taskbar button.active { background: #45475a; }
#clock, #pulseaudio, #network, #battery, #tray { padding: 0 10px; }
EOF
    chown -R "$GI_USER:$GI_USER" "$c" "$h/Pictures" 2>/dev/null
    return 0
}

c_cleanup() {
    emerge --depclean --color=n >> "$GI_DIR/logs/depclean.log" 2>&1 || warn "depclean reported problems (see logs)"
    gi_emerge preserved-rebuild normal @preserved-rebuild || warn "@preserved-rebuild had problems"
    return 0
}

c_services() {
    local s rl
    for s in elogind:boot dbus:default display-manager:default NetworkManager:default bluetooth:default cupsd:default \
             power-profiles-daemon:default sysklogd:default zram-init:boot preload:default cronie:default chronyd:default local:default; do
        rl="${s#*:}"; s="${s%%:*}"
        [ -x "/etc/init.d/$s" ] && rc-update add "$s" "$rl" >/dev/null 2>&1 && ok "service $s ($rl)"
    done
    # clock: chrony keeps system time on NTP and (rtcsync) the hardware clock in UTC; without it a
    # hardware clock left in local time by another OS stays hours off forever
    local cf=/etc/chrony/chrony.conf
    if [ -f "$cf" ]; then
        grep -qE '^(pool|server) ' "$cf" || echo 'pool 2.gentoo.pool.ntp.org iburst' >> "$cf"
        grep -q '^makestep' "$cf" || echo 'makestep 1.0 3' >> "$cf"
        grep -q '^rtcsync' "$cf" || echo 'rtcsync' >> "$cf"
    fi
    sed -i 's/^clock=.*/clock="UTC"/' /etc/conf.d/hwclock 2>/dev/null
    hwclock --systohc --utc >/dev/null 2>&1 && ok "hardware clock set (UTC)"
    # NetworkManager owns the network: no stray dhcpcd from the ISO-style setup
    rc-update del dhcpcd default >/dev/null 2>&1 || true
    return 0
}

desktop_bins() {    # what must exist for the chosen desktop to start
    case "$1" in
        plasma) echo "startplasma-wayland sddm" ;;
        gnome)  echo "gnome-shell gnome-session gdm" ;;
        xfce)   echo "startxfce4 xfwm4 lightdm lightdm-gtk-greeter Xorg" ;;
        mate)   echo "mate-session marco lightdm lightdm-gtk-greeter Xorg" ;;
        labwc)  echo "labwc greetd tuigreet waybar wofi foot" ;;
    esac
}

c_final() {
    grub-mkconfig -o /boot/grub/grub.cfg >> "$GI_DIR/logs/grub.log" 2>&1 || return 1
    local problems=0
    [ -s /boot/grub/grub.cfg ] && grep -q vmlinuz /boot/grub/grub.cfg || { err "grub.cfg has no kernel entry"; problems=1; }
    id "$GI_USER" >/dev/null || { err "user $GI_USER missing"; problems=1; }
    local b; for b in $(desktop_bins "$GI_DESKTOP"); do
        PATH="$PATH:/usr/sbin:/sbin" command -v "$b" >/dev/null || { err "$GI_DESKTOP: $b is not installed"; problems=1; }
    done
    {
        echo "Installed by gentoo-autoinstall $GI_VERSION on $(date '+%F %T')"
        echo "Packages: $(ls -d /var/db/pkg/*/* | wc -l)   Kernel: $(ls /boot/vmlinuz-* | xargs -n1 basename | tr '\n' ' ')"
        echo "Flags: $(grep '^COMMON_FLAGS' $ETC_P/make.conf)"
        echo "Packages on a lighter flag tier: $(grep -c . $ETC_P/package.env/zz-gentoo-autoinstall 2>/dev/null)"
        sed 's/^/  /' $ETC_P/package.env/zz-gentoo-autoinstall 2>/dev/null
    } > "$GI_DIR/report.head"
    flags_report / "$GI_DIR/flags-report.html" >> "$GI_DIR/report.head" 2>&1
    ln -sf gentoo-autoinstall /usr/local/sbin/gentoo-update      # updates keep the automatic fallback
    echo "Updates: run 'gentoo-update' (same automatic flag fallback). Proof page: $GI_DIR/flags-report.html" >> "$GI_DIR/report.head"
    cat "$GI_DIR/report.head" "$GI_DIR/report.txt" 2>/dev/null > "$GI_DIR/report.full"; mv "$GI_DIR/report.full" "$GI_DIR/report.txt"
    return $problems
}

chroot_main() {
    GI_ROOTPFX=""
    GI_LOGROOT="$GI_DIR/logs"; GI_MAINLOG="$GI_LOGROOT/install.log"
    # shellcheck disable=SC1090
    source "$GI_DIR/config"; source "$GI_DIR/hw.conf"
    touch "$GI_DIR/report.txt" "$GI_DIR/tiers"
    src_profile
    export PS1="(chroot) "
    resolve_march; write_uselto_tier
    if done_step makeconf-hard; then GI_HARD_FLAGS="$(sed -n 's/^COMMON_FLAGS="\(.*\)"/\1/p' $ETC_P/make.conf)"; fi

    run_step sync           c_sync
    run_step profile        c_profile
    run_step makeconf-safe  c_makeconf_safe
    run_step toolchain      c_toolchain
    run_step makeconf-hard  c_makeconf_hard
    run_step python-perl    c_pybits
    run_step git-sync       c_gitsync
    run_step build-tools    c_buildtools
    run_step world          c_world
    run_step devtools       c_devtools
    run_step kernel         c_kernel
    run_step sysconfig      c_sysconfig
    run_step mtp            c_mtp
    run_step desktop        c_desktop
    run_step admin          c_admin
    run_step network        c_net
    run_step audio          c_audio
    run_step graphics       c_graphics
    run_step cli            c_cli
    run_step dev            c_dev
    run_step printing       c_print
    run_step power          c_power
    run_step zsh            c_zsh
    run_step multimedia     c_multimedia
    run_step extras         c_extras
    run_step swap-zram      c_swapzram
    run_step android        c_android
    run_step user           c_user
    run_step ccache         c_ccache
    run_step login          c_login
    run_step themes         c_themes
    run_step cleanup        c_cleanup
    run_step services       c_services
    run_step final          c_final
    done_step chroot-complete || mark_step chroot-complete
}

# ---- proof: which flags every installed package was REALLY built with ---------------------------
# Source of truth = portage's own build record: /var/db/pkg/<pkg>/environment.bz2 holds the environment the
# build actually ran with (after any flag filtering done by the Gentoo ebuild itself). Only packages that
# installed machine code (ELF files) count: for data/python/-bin packages compiler flags do not matter.
flags_report() {    # flags_report ROOT [HTML_OUT]
    python3 - "${1:-/}" "${2:-}" "$GI_VERSION" <<'PYEOF'
import bz2, html, os, re, sys, time
root, out, ver = sys.argv[1], sys.argv[2], sys.argv[3]
J = lambda *a: os.path.join(root, *[x.lstrip("/") for x in a])
vdb = J("var/db/pkg")
def rd(*a):          # path relative to ROOT
    try: return open(J(*a), errors="replace").read().strip()
    except OSError: return ""
def rdv(d, n):       # file inside a vdb package dir (d is already a full path)
    try: return open(os.path.join(d, n), errors="replace").read().strip()
    except OSError: return ""
start = int(rd("var/lib/gentoo-autoinstall/rebuild.start") or 0)
tier = {}
for line in rd("etc/portage/package.env/zz-gentoo-autoinstall").splitlines():
    m = re.search(r"# gi:(\S+)", line)
    if m: tier[m.group(1)] = "nolto" if "gi-nolto" in line else ("safe" if "gi-safe" in line else "jobs")
def envflags(d):
    f = {}
    try:
        for line in bz2.open(os.path.join(d, "environment.bz2"), "rt", errors="replace"):
            m = re.match(r'declare -x (CFLAGS|CXXFLAGS|LDFLAGS|RUSTFLAGS)="(.*)"$', line.rstrip("\n"))
            if m: f[m.group(1)] = m.group(2)
    except OSError: pass
    return f
def has_elf(d):
    n = 0
    for line in open(os.path.join(d, "CONTENTS"), errors="replace") if os.path.exists(os.path.join(d, "CONTENTS")) else []:
        if not line.startswith("obj "): continue
        path = line[4:].rsplit(" ", 2)[0]
        if not re.search(r"/(s?bin|lib(64|exec)?)/", path): continue
        n += 1
        if n > 60: break
        try:
            with open(J(path), "rb") as fh:
                if fh.read(4) == b"\x7fELF": return True
        except OSError: pass
    return False
def info(cfl):
    t = cfl.split()
    olev = [x for x in t if re.match(r"-O\S*$", x)]
    lto = [x for x in t if x.startswith("-flto") or x == "-fno-lto"]
    return {"native": "-march=" in t, "O3": bool(olev) and olev[-1] == "-O3",
            "lto": bool(lto) and lto[-1] != "-fno-lto", "graphite": "-fgraphite-identity" in t}
rows = []
for cat in sorted(os.listdir(vdb)) if os.path.isdir(vdb) else []:
    for name in sorted(os.listdir(os.path.join(vdb, cat))):
        d = os.path.join(vdb, cat, name)
        m = re.match(r"^(.*?)-(\d[^-]*)(-r\d+)?$", name)
        cp = cat + "/" + (m.group(1) if m else name)
        ef = envflags(d); cfl = ef.get("CFLAGS", rdv(d, "CFLAGS"))
        bt = int(rdv(d, "BUILD_TIME") or 0)
        bdep = rdv(d, "BDEPEND") + " " + rdv(d, "DEPEND")
        r = {"cpv": cat + "/" + name, "cp": cp, "cflags": cfl, "rust": ef.get("RUSTFLAGS", "")}
        if cat in ("virtual", "acct-user", "acct-group", "sec-keys") or name.split("-")[-1] == "bin" or "-bin-" in name or not has_elf(d):
            r["cls"] = "nocode"
        else:
            i = info(cfl); r.update(i)
            if all(i.values()): r["cls"] = "hard"
            elif tier.get(cp) in ("nolto", "safe"): r["cls"] = "fb-" + tier[cp]
            elif cp == "sys-devel/gcc": r["cls"] = "toolchain"
            elif start and bt < start: r["cls"] = "old"
            elif not i["native"]: r["cls"] = "old"
            else: r["cls"] = "ebuild"
            r["missing"] = " ".join(k for k in ("native", "O3", "lto", "graphite") if not i[k])
            r["go"] = "dev-lang/go" in bdep
        rows.append(r)
code = [r for r in rows if r["cls"] != "nocode"]
C = lambda c: [r for r in code if r["cls"] == c]
pct = lambda n, d: (100.0 * n / d) if d else 0.0
cov = {k: sum(1 for r in code if r.get(k)) for k in ("native", "O3", "lto", "graphite")}
LBL = {"hard": "hardcore: -march=native -O3 -flto graphite", "ebuild": "hardcore, but the Gentoo ebuild itself removed a flag",
       "fb-nolto": "fallback of this installer: no LTO (still -O3 graphite native)", "fb-safe": "fallback of this installer: -O2",
       "toolchain": "GCC (toolchain.eclass uses its own flags)", "old": "built before the hardcore switch (stage3 / safe toolchain)"}
lines = [f"Flags proof - {len(rows)} installed packages, {len(code)} contain machine code (source: /var/db/pkg/*/*/environment.bz2)"]
for c in ("hard", "ebuild", "fb-nolto", "fb-safe", "toolchain", "old"):
    n = len(C(c)); lines.append(f"  {n:5d}  {pct(n, len(code)):5.1f}%  {LBL[c]}")
lines.append(f"  {len(rows) - len(code):5d}         no machine code / prebuilt (-bin, virtual, data, python): flags do not apply")
lines.append("  per flag:  " + "   ".join(f"{k} {pct(v, len(code)):.1f}%" for k, v in cov.items()))
miss = {}
for r in C("ebuild"):
    for k in r["missing"].split(): miss[k] = miss.get(k, 0) + 1
if miss: lines.append("  removed by ebuilds: " + ", ".join(f"{k} in {v}" for k, v in sorted(miss.items(), key=lambda x: -x[1])))
print("\n".join(lines))
if not out: sys.exit(0)
e = html.escape
css = """:root{--accent:#58a6ff;--ok:#2ea043;--warn:#d29922;--bad:#f85149;--ink:#c9d1d9;--mut:#8b949e;--bg:#0d1117}
*{box-sizing:border-box}body{font-family:system-ui,-apple-system,"Segoe UI",Roboto,sans-serif;color:var(--ink);background:var(--bg);margin:0;line-height:1.6;font-size:17px}
.wrap{max-width:1100px;margin:0 auto;padding:24px 20px 60px}header{border-bottom:3px solid var(--accent);padding:18px 0 14px;margin-bottom:22px}
h1{font-size:1.7rem;margin:0 0 6px}.meta{color:var(--mut);font-size:.9rem}h2{font-size:1.3rem;margin:38px 0 10px;padding-bottom:6px;border-bottom:1px solid #30363d;color:var(--accent)}
code{font-family:ui-monospace,Consolas,monospace;font-size:.8em;background:#2d333b;padding:1px 5px;border-radius:4px}
.box{border-left:4px solid var(--accent);background:#161b22;padding:14px 18px;border-radius:0 10px 10px 0;margin:16px 0}
.big{display:flex;gap:14px;flex-wrap:wrap;margin:18px 0}.big div{flex:1;min-width:180px;background:#161b22;border:1px solid #30363d;border-radius:12px;padding:14px 16px}
.big b{display:block;font-size:2rem;line-height:1.1}.big span{color:var(--mut);font-size:.9rem}
.bar{display:flex;align-items:center;gap:10px;margin:6px 0}.bar span{width:150px;font-family:ui-monospace,monospace;font-size:.85rem}
.bar i{display:block;height:16px;border-radius:8px;background:var(--ok)}.bar em{font-style:normal;color:var(--mut);font-size:.85rem}
table{width:100%;border-collapse:collapse;font-size:.85rem}td,th{text-align:left;padding:5px 8px;border-bottom:1px solid #21262d;vertical-align:top}
td code{font-size:.75rem}details{margin:10px 0}summary{cursor:pointer;color:var(--accent)}
.footer{margin-top:40px;color:var(--mut);font-size:.85rem;border-top:1px solid #30363d;padding-top:12px}"""
h = [f'<!DOCTYPE html><html lang="en"><head><meta charset="utf-8"><title>Flags proof</title><style>{css}</style></head><body><div class="wrap">',
     f'<header><h1>Flags proof: what every package was really built with</h1><div class="meta">{time.strftime("%d/%m/%Y %H:%M")} · gentoo-autoinstall {e(ver)} · '
     f'{len(rows)} installed packages, {len(code)} with machine code · source: portage build records (environment.bz2)</div></header>',
     f'<div class="big"><div><b style="color:var(--ok)">{pct(len(C("hard")), len(code)):.1f}%</b><span>{len(C("hard"))} packages fully hardcore</span></div>'
     f'<div><b style="color:var(--warn)">{len(C("fb-nolto")) + len(C("fb-safe"))}</b><span>installer fallbacks (no LTO / -O2)</span></div>'
     f'<div><b>{len(C("ebuild"))}</b><span>flag removed by the Gentoo ebuild itself</span></div>'
     f'<div><b style="color:var(--mut)">{len(rows) - len(code)}</b><span>no machine code / prebuilt</span></div></div>',
     '<h2>Each flag, share of packages with machine code</h2>']
for k, lab in (("native", "-march=native"), ("O3", "-O3"), ("lto", "-flto"), ("graphite", "graphite")):
    p = pct(cov[k], len(code)); h.append(f'<div class="bar"><span>{lab}</span><i style="width:{p * 6:.0f}px"></i><em>{p:.1f}% ({cov[k]})</em></div>')
for c in ("fb-nolto", "fb-safe", "ebuild", "toolchain", "old"):
    rs = C(c)
    if not rs: continue
    h.append(f'<h2>{e(LBL[c])} ({len(rs)})</h2><table><tr><th>package</th><th>missing</th><th>CFLAGS the build used</th></tr>')
    for r in rs: h.append(f'<tr><td>{e(r["cpv"])}{" <em>(Go)</em>" if r.get("go") else ""}</td><td>{e(r.get("missing", ""))}</td><td><code>{e(r["cflags"])}</code></td></tr>')
    h.append('</table>')
h.append(f'<details><summary>All {len(C("hard"))} fully hardcore packages</summary><p>' + ", ".join(e(r["cpv"]) for r in C("hard")) + '</p></details>')
h.append('<div class="footer">"no LTO / -O2" fallbacks belong to one version only: the next version of that package is tried with the hardcore flags again (gentoo-update).</div></div></body></html>')
open(out, "w").write("\n".join(h))
print("HTML: " + out)
PYEOF
}

# ---- installed system: update with the same automatic fallback ---------------------------------
themes_main() {     # --themes: install/refresh the chosen theme now and make it the default look
    [ "$EUID" -eq 0 ] || die "run as root"
    GI_ROOTPFX=""; GI_LOGROOT="$GI_DIR/logs"; mkdir -p "$GI_LOGROOT"; GI_MAINLOG="$GI_LOGROOT/themes.log"
    # shellcheck disable=SC1090
    [ -f "$GI_DIR/config" ] && source "$GI_DIR/config"
    GI_DESKTOP="${GI_DESKTOP:-plasma}"; GI_THEME="${GI_THEME:-none}"
    [ "$GI_THEME" = none ] && { info "no theme chosen (GI_THEME=none in $GI_DIR/config)"; return 0; }
    theme_refresh force; theme_apply
}

update_main() {
    [ "$EUID" -eq 0 ] || die "run as root"
    GI_ROOTPFX=""; GI_LOGROOT="$GI_DIR/logs"; mkdir -p "$GI_LOGROOT"; GI_MAINLOG="$GI_LOGROOT/update.log"
    touch "$GI_DIR/tiers" "$GI_DIR/report.txt"
    # shellcheck disable=SC1090
    [ -f "$GI_DIR/hw.conf" ] && source "$GI_DIR/hw.conf"
    # shellcheck disable=SC1090
    [ -f "$GI_DIR/config" ] && source "$GI_DIR/config"
    GI_DESKTOP="${GI_DESKTOP:-plasma}"; GI_THEME="${GI_THEME:-none}"
    src_profile
    header "gentoo-update $(date '+%F %T')"
    emerge --sync >> "$GI_LOGROOT/sync.log" 2>&1 || die "emerge --sync failed (see $GI_LOGROOT/sync.log)"
    local label="update-$(date +%Y%m%d-%H%M)"
    [ "${HW_GPU_NVIDIA:-n}" = y ] && nvidia_patches      # carry the freeze fix to a new driver version
    gi_emerge "$label" normal @world || die "the update stopped (see $GI_LOGROOT/emerge-$label.log)"
    gi_emerge "$label-preserved" normal @preserved-rebuild || warn "@preserved-rebuild had problems"
    theme_refresh || warn "theme refresh had problems (the installed theme stays)"
    flags_report / "$GI_DIR/flags-report.html"
    ok "System updated. Optional cleanup: emerge --depclean --ask"
}

# ---- development: validate configs + dependency resolution in a stage3 container -------------
validate_main() {
    GI_ROOTPFX=""; GI_DIR=/var/lib/gentoo-autoinstall; mkdir -p "$GI_DIR/logs"; GI_MAINLOG="$GI_DIR/logs/install.log"
    : > "$GI_DIR/report.txt"; touch "$GI_DIR/tiers"
    HW_FIRMWARE=uefi HW_NPROC=$(nproc) HW_RAM_GB=16 HW_CPU_VENDOR=intel HW_CPU_MODEL=validate HW_GPU_INTEL=y HW_GPU_AMD=n
    HW_GPU_NVIDIA=n HW_NVIDIA_GEN=none HW_VIDEO_CARDS="intel virgl" HW_JOBS=4 HW_PKG_JOBS=1 HW_HEAVY_JOBS=2 HW_WIFI_INTEL=y
    GI_HARD_FLAGS="$HARD_FLAGS"; GI_DESKTOP="${GI_DESKTOP:-plasma}"
    local -n vde="PKG_DE_${GI_DESKTOP^^}"
    echo "== desktop: $GI_DESKTOP  profile: $(profile_for "$GI_DESKTOP") =="
    eselect profile set "$(profile_for "${GI_DESKTOP:-plasma}")" || exit 1
    write_portage_files; write_makeconf hard
    local all=("${PKG_ESSENTIALS[@]}" "${PKG_DEVTOOLS[@]}" "${PKG_FIRMWARE[@]}" sys-firmware/intel-microcode sys-boot/grub
        sys-boot/os-prober sys-kernel/gentoo-kernel "${PKG_MTP[@]}" "${PKG_GUI_COMMON[@]}" "${vde[@]}" "${PKG_ADMIN[@]}" "${PKG_NET[@]}"
        "${PKG_AUDIO[@]}" "${PKG_GRAPHICS[@]}" media-libs/libva-intel-driver media-libs/libva-intel-media-driver "${PKG_CLI[@]}"
        "${PKG_DEV[@]}" "${PKG_PRINT[@]}" "${PKG_POWER[@]}" "${PKG_ZSH[@]}" "${PKG_MULTIMEDIA[@]}" "${PKG_EXTRAS[@]}" sys-block/zram-init
        dev-vcs/git x11-themes/tela-icon-theme x11-themes/papirus-icon-theme x11-themes/arc-theme)
    mapfile -t all < <(existing_atoms "${all[@]}" | awk '!s[$0]++')
    echo "== resolving ${#all[@]} atoms + @world (emptytree) =="
    # pass A = the hardcore rebuild of stage3 (+ toolchain); pass B = every package group on top
    vpass() {   # vpass NAME emerge-args...
        local n="$1" i rc; shift
        for i in 1 2 3 4 5 6; do
            CONFIG_PROTECT_MASK=/etc/portage emerge --pretend --verbose --with-bdeps=y --backtrack=200 --color=n \
                --autounmask=y --autounmask-use=y --autounmask-license=y --autounmask-keep-masks=y --autounmask-write=y \
                "$@" > "$GI_DIR/logs/validate-$n-$i.out" 2>&1
            rc=$?
            echo "pass $n.$i: rc=$rc  packages=$(grep -c '^\[ebuild' "$GI_DIR/logs/validate-$n-$i.out")"
            [ "$rc" -eq 0 ] && return 0
            grep -q 'Autounmask changes successfully written' "$GI_DIR/logs/validate-$n-$i.out" || return 1
        done
        return 1
    }
    date +%s > "$GI_DIR/rebuild.start"
    mapfile -t inst < <(installed_rebuild_set)
    vpass A --oneshot "${inst[@]}"
    vpass B --update --deep --newuse @world "${all[@]}"
    local last; last="$(ls -1v "$GI_DIR"/logs/validate-B-*.out 2>/dev/null | tail -1)"
    if [ -n "$last" ]; then
        echo "== KDE packages pulled in: $(grep -cE '^\[ebuild[^]]*\] (kde-frameworks|kde-plasma|kde-apps)/' "$last")   Qt packages: $(grep -cE '^\[ebuild[^]]*\] dev-qt/' "$last") =="
        [ "$GI_DESKTOP" != plasma ] && grep -E '^\[ebuild[^]]*\] (kde-frameworks|kde-plasma|kde-apps)/' "$last" | head -20
    fi
    echo "== autounmask wrote =="; cat $ETC_P/package.use/zz-autounmask $ETC_P/package.license/zz-autounmask 2>/dev/null | grep -v '^#'
    cat "$GI_DIR/report.txt"
}

# =============================================================================================
main() {
    GI_ORIG_SELF="$GI_SELF"
    local a mode=live notmux=n
    GI_ANSWERS=""; GI_FR_ROOT=/; GI_FR_HTML=""
    [ "$(basename "$0")" = gentoo-update ] && mode=update
    while [ $# -gt 0 ]; do
        case "$1" in
            --chroot)   mode=chroot ;;
            --validate) mode=validate ;;
            --status)   mode=status ;;
            --update)   mode=update ;;
            --themes)   mode=themes ;;
            --flags-report) mode=flags ;;
            --root)     GI_FR_ROOT="$2"; shift ;;
            --html)     GI_FR_HTML="$2"; shift ;;
            --answers)  GI_ANSWERS="$(readlink -f "$2")"; shift ;;
            --no-tmux)  notmux=y ;;
            -h|--help)  sed -n '2,/^set -uo/p' "$GI_SELF" | sed '$d'; exit 0 ;;
            *) die "unknown option $1" ;;
        esac
        shift
    done
    case "$mode" in
        chroot)   chroot_main; exit $? ;;
        validate) validate_main; exit $? ;;
        status)   live_status; exit 0 ;;
        update)   update_main; exit $? ;;
        themes)   themes_main; exit $? ;;
        flags)    flags_report "$GI_FR_ROOT" "$GI_FR_HTML"; exit $? ;;
    esac
    # live mode: run inside tmux so a closed SSH session / terminal does not kill a day-long build
    if [ "$notmux" = n ] && [ -z "${TMUX:-}" ] && command -v tmux >/dev/null; then
        if tmux has-session -t gentoo-install 2>/dev/null; then exec tmux attach -t gentoo-install; fi
        local args=(); [ -n "$GI_ANSWERS" ] && args+=(--answers "$GI_ANSWERS")
        tmux new-session -d -s gentoo-install -n install "bash '$GI_SELF' --no-tmux ${args[*]}; echo; read -r -p 'Press Enter to close this window.'"
        tmux new-window -d -t gentoo-install -n log "while :; do f=\$(ls -t $GI_TARGET$GI_DIR/logs/*.log 2>/dev/null | head -1); [ -n \"\$f\" ] && tail -n 40 -F \"\$f\"; sleep 5; done"
        [ -t 0 ] && exec tmux attach -t gentoo-install
        echo "Started in tmux session 'gentoo-install' (attach: tmux attach -t gentoo-install)"; exit 0
    fi
    trap 'echo; warn "Interrupted. Finished steps are saved: run the same command again to resume."; exit 130' INT
    live_main
}

main "$@"
