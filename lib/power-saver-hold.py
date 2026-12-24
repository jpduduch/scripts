#!/usr/bin/python3
"""Keeps the machine on the power-saver profile until stdin closes.

Usage: power-saver-hold.py NAME   (the program the hold is for)

For lib/night.sh. Prints "ok" once the profile is held, else "error: ...".
The power profile service (tuned-ppd or power-profiles-daemon) drops the hold
when this process goes away, however it ends, and the previous profile comes
back; no root needed. The caller keeps the other end of stdin open, so its own
death, kill -9 included, ends this.

Runs on the system's python3: gi (python3-gobject) is a system package.
"""

import sys

NAME = "org.freedesktop.UPower.PowerProfiles"
PATH = "/org/freedesktop/UPower/PowerProfiles"

try:
    from gi.repository import Gio, GLib

    bus = Gio.bus_get_sync(Gio.BusType.SYSTEM, None)
    bus.call_sync(
        NAME, PATH, NAME, "HoldProfile",
        GLib.Variant("(sss)", ("power-saver", "quiet video encoding", sys.argv[1])),
        None, Gio.DBusCallFlags.NONE, -1, None,
    )
except Exception as e:  # no gi, no service, no such profile, refused
    reply = "error: " + " ".join(str(e).split())
else:
    reply = "ok"

print(reply, flush=True)
# After an error too: bash forgets a coprocess that ends before it is read.
sys.stdin.read()
