"""Test fixture: put the tty in raw mode and append every input byte to a file.

Usage: rawecho.py OUT [--bracketed]

Prints READY once the terminal is raw (and bracketed paste is on when
asked), so a test knows input will arrive unmodified by the line discipline.
"""
import os
import sys
import tty

out = sys.argv[1]
tty.setraw(0)
if "--bracketed" in sys.argv:
    os.write(1, b"\x1b[?2004h")
os.write(1, b"READY\r\n")
with open(out, "ab", buffering=0) as f:
    while True:
        data = os.read(0, 4096)
        if not data:
            break
        f.write(data)
