#!/usr/bin/env python3
"""Runs a command on a real pseudo terminal and types into it.

    pty-type.py <output file> <command> [<wait for> <keys>]...

It waits until the output has the text <wait for> (after what it matched before), then
types <keys>, with the escapes of Python (\\x7f, \\n). A number as <wait for> is a pause
in seconds. Keys that start with hold: are sent again and again until the end, as from a
stuck key. The output goes to the file. The exit status is that of the command, or 128
plus the signal. A text that does not come in 60 seconds is status 124.

The keys come from the arguments of this script, which is only for tests, so a check
that looks for a passphrase in argument lists looks at the calls of its doubles.
"""
import os
import pty
import re
import select
import sys
import time

target, command = sys.argv[1:3]
steps = list(zip(sys.argv[3::2], sys.argv[4::2]))
pid, fd = pty.fork()
if pid == 0:
    os.execvp("bash", ["bash", "-c", command])
os.set_blocking(fd, False)
out = b""
held = b""
seen = 0
pause = 0.0
deadline = time.time() + 60
status = None
while True:
    if steps:
        want, keys = steps[0]
        if re.fullmatch(r"[0-9.]+", want):
            pause = pause or time.time() + float(want)
            ready = time.time() >= pause
        else:
            at = out.find(want.encode(), seen)
            ready = at >= 0
            if ready:
                seen = at + len(want)
        if ready:
            steps.pop(0)
            pause = 0.0
            deadline = time.time() + 60
            typed = keys.removeprefix("hold:").encode().decode("unicode_escape").encode("latin1")
            if keys.startswith("hold:"):
                held = typed
            else:
                os.write(fd, typed)
            continue
    if held:
        try:
            os.write(fd, held)
        except OSError:
            pass  # nobody reads it, or the command ended
    if select.select([fd], [], [], 0.02)[0]:
        try:
            data = os.read(fd, 65536)
        except OSError:
            data = b""
        if not data:
            break
        out += data
    elif time.time() > deadline:
        os.kill(pid, 9)
        status = 124
        break
code = os.waitpid(pid, 0)[1]
if status is None:
    status = 128 + os.WTERMSIG(code) if os.WIFSIGNALED(code) else os.WEXITSTATUS(code)
with open(target, "wb") as handle:
    handle.write(out)
sys.exit(status)
