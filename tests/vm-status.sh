#!/usr/bin/env bash
# desc: Short progress report of a gentoo-install.sh run inside the QEMU test VM. usage: vm-status.sh WORKDIR [lines]
W="${1:?workdir}"; N="${2:-12}"
ssh -i "$W/id_test" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 root@127.0.0.1 "
L=/mnt/gentoo/var/lib/gentoo-autoinstall
echo \"steps: \$(tr '\n' ' ' < \$L/state 2>/dev/null)\"
echo \"load: \$(cut -d' ' -f1-3 /proc/loadavg)  mem: \$(free -g | awk '/Mem/{print \$3\"/\"\$2\"G\"}')  swap: \$(free -g | awk '/Swap/{print \$3\"G\"}')  disk: \$(df -h /mnt/gentoo 2>/dev/null | awk 'NR==2{print \$3\"/\"\$2}')\"
tail -n $N \$L/logs/install.log 2>/dev/null | cut -c1-200
grep -E '>>> emerge|::: completed' /mnt/gentoo/var/log/emerge.log 2>/dev/null | tail -2 | cut -c1-160
[ -s \$L/report.txt ] && { echo '--- report:'; tail -5 \$L/report.txt; }
tmux has-session -t gentoo-install 2>/dev/null || echo 'TMUX SESSION GONE'
"
