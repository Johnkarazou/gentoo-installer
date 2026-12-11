#!/usr/bin/env bash
# desc: QEMU/KVM test rig for gentoo-install.sh: boots the official ISO (UEFI, NVMe, virtio GPU), runs the installer, boots the result.
#
# usage: qemu-test.sh WORKDIR create [DISK_GB]   - new empty disk + UEFI vars
#        qemu-test.sh WORKDIR live ISO           - boot the ISO (serial on WORKDIR/serial.sock, ssh on 127.0.0.1:2222)
#        qemu-test.sh WORKDIR disk               - boot the installed disk (VNC 127.0.0.1:5905, QMP WORKDIR/qmp.sock)
#        qemu-test.sh WORKDIR shot OUT.png       - screenshot of the VM screen
#        qemu-test.sh WORKDIR stop
# env:   VM_CPUS (default nproc-2), VM_RAM_GB (default 22)
set -euo pipefail
W="${1:?workdir}"; cmd="${2:?command}"; shift 2
mkdir -p "$W"; cd "$W"
CPUS="${VM_CPUS:-$(( $(nproc) - 2 ))}"; RAM="${VM_RAM_GB:-22}"
CODE=/usr/share/edk2/ovmf/OVMF_CODE.fd; VARS_TPL=/usr/share/edk2/ovmf/OVMF_VARS.fd

common() {
    echo -machine q35,accel=kvm -cpu host -smp "$CPUS" -m "${RAM}G" \
        -drive if=pflash,format=raw,readonly=on,file=$CODE -drive if=pflash,format=raw,file=$W/vars.fd \
        -drive file=$W/disk.qcow2,if=none,id=d0,format=qcow2,cache=none,aio=io_uring,discard=unmap \
        -device nvme,drive=d0,serial=GENTOOTEST01 \
        -netdev user,id=n0,hostfwd=tcp:127.0.0.1:2222-:22 -device virtio-net-pci,netdev=n0 \
        -device virtio-vga -display vnc=127.0.0.1:5 -qmp unix:$W/qmp.sock,server,nowait \
        -serial unix:$W/serial.sock,server,nowait -daemonize -pidfile $W/qemu.pid
}

case "$cmd" in
    create)
        qemu-img create -f qcow2 disk.qcow2 "${1:-120}G" >/dev/null
        cp "$VARS_TPL" vars.fd
        [ -f id_test ] || ssh-keygen -q -t ed25519 -N '' -f id_test -C gentoo-vm-test
        echo "created $W/disk.qcow2 (${1:-120}G)" ;;
    live)
        ISO="$(readlink -f "${1:?iso}")"; mkdir -p isoboot
        [ -f isoboot/gentoo ] || 7z e -y -oisoboot "$ISO" boot/gentoo boot/gentoo.igz >/dev/null
        LABEL="$(blkid -s LABEL -o value "$ISO" 2>/dev/null || isoinfo -d -i "$ISO" | awk -F': ' '/Volume id/{print $2}')"
        # shellcheck disable=SC2046
        qemu-system-x86_64 $(common) -cdrom "$ISO" -kernel isoboot/gentoo -initrd isoboot/gentoo.igz \
            -append "root=live:CDLABEL=$LABEL rd.live.dir=/ rd.live.squashimg=image.squashfs cdroot console=tty0 console=ttyS0,115200"
        echo "live ISO booting (label $LABEL), pid $(cat qemu.pid)" ;;
    disk)
        # shellcheck disable=SC2046
        qemu-system-x86_64 $(common)
        echo "installed disk booting, pid $(cat qemu.pid), VNC 127.0.0.1:5905" ;;
    shot)
        OUT="$(readlink -f "${1:?out.png}")"
        python3 - "$W/qmp.sock" "$OUT" <<'PY'
import json, socket, sys
s = socket.socket(socket.AF_UNIX); s.connect(sys.argv[1]); f = s.makefile('rw')
f.readline(); f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
f.write(json.dumps({"execute": "screendump", "arguments": {"filename": sys.argv[2], "format": "png"}}) + "\n"); f.flush()
print(f.readline().strip())
PY
        ;;
    stop)
        [ -f qemu.pid ] && kill "$(cat qemu.pid)" 2>/dev/null && echo stopped || echo "not running" ;;
    *) echo "unknown command $cmd" >&2; exit 2 ;;
esac
