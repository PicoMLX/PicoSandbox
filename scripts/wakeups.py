"""Counts a process's wakeups over an interval, without root.

`top`'s IDLEW column reads 0 without root; proc_pid_rusage works on your own processes.

Usage: python3 -I scripts/wakeups.py <pid> [seconds]   (default 30 s)
"""
import ctypes
import struct
import sys
import time

libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
RUSAGE_INFO_V0 = 0


def interrupt_wakeups(pid):
    buffer = ctypes.create_string_buffer(512)
    if libproc.proc_pid_rusage(pid, RUSAGE_INFO_V0, buffer) != 0:
        raise SystemExit(f"proc_pid_rusage failed for {pid}")
    # rusage_info_v0: uuid[16], then uint64 user_time, system_time, pkg_idle_wkups, interrupt_wkups
    return struct.unpack_from("<4Q", buffer.raw, 16)[3]


pid, seconds = int(sys.argv[1]), float(sys.argv[2]) if len(sys.argv) > 2 else 30
before = interrupt_wakeups(pid)
time.sleep(seconds)
woke = interrupt_wakeups(pid) - before
print(f"pid {pid}: {woke} wakeups in {seconds:.0f} s ({woke / seconds:.2f}/s)")
