#!/usr/bin/env python3
# desc: Talk to a QEMU serial console socket: send lines, wait for a regex. usage: serial.py SOCK [--wait REGEX] [--send LINE]... [--timeout S]
import re, socket, sys, time

def main():
    a = sys.argv[1:]
    sock, ops, timeout = a[0], [], 120.0
    i = 1
    while i < len(a):
        if a[i] in ("--wait", "--send"): ops.append((a[i], a[i + 1])); i += 2
        elif a[i] == "--timeout": timeout = float(a[i + 1]); i += 2
        else: sys.exit("bad arg " + a[i])
    s = socket.socket(socket.AF_UNIX); s.connect(sock); s.settimeout(0.5)
    buf = ""
    for op, arg in ops:
        if op == "--send":
            s.sendall((arg + "\r").encode()); time.sleep(0.3); continue
        end = time.time() + timeout
        while time.time() < end:
            try:
                d = s.recv(65536).decode("utf-8", "replace")
                buf += d; sys.stdout.write(d); sys.stdout.flush()
            except socket.timeout:
                s.sendall(b"")
            if re.search(arg, buf): buf = ""; break
        else:
            sys.exit(f"\n[serial.py] timeout waiting for {arg!r}")
    # drain briefly
    end = time.time() + 1.5
    while time.time() < end:
        try: sys.stdout.write(s.recv(65536).decode("utf-8", "replace"))
        except socket.timeout: pass

main()
