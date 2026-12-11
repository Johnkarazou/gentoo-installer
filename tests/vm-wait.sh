#!/usr/bin/env bash
# desc: Block until the VM install's step list changes, a WARN/ERR appears, or the tmux session ends. usage: vm-wait.sh WORKDIR [max_seconds]
W="${1:?workdir}"; MAX="${2:-2700}"
S=(ssh -i "$W/id_test" -p 2222 -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o BatchMode=yes -o LogLevel=ERROR -o ConnectTimeout=10 root@127.0.0.1)
L=/mnt/gentoo/var/lib/gentoo-autoinstall
q() { "${S[@]}" "md5sum < $L/state | cut -c1-8; wc -l < $L/logs/install.log; tmux has-session -t gentoo-install 2>/dev/null && echo up || echo gone" 2>/dev/null; }
read -r s0 n0 _ < <(q | tr "\n" " "; echo)
end=$((SECONDS + MAX))
while [ $SECONDS -lt $end ]; do
    sleep 60
    read -r s n t < <(q | tr "\n" " "; echo) || continue
    [ -z "$s" ] && continue
    new="$("${S[@]}" "tail -n +$((n0+1)) $L/logs/install.log | grep -E 'WARN|ERR' | tail -5" 2>/dev/null)"
    if [ "$s" != "$s0" ] || [ "$t" = gone ] || [ -n "$new" ]; then
        echo "CHANGE (tmux $t)"; [ -n "$new" ] && echo "$new"; exit 0
    fi
done
echo "NO CHANGE in ${MAX}s"
