#!/usr/bin/env python3
"""Make no macOS crash report for this process and its children.

Usage: python3 scripts/no_crash_reports.py PROGRAM [ARGUMENT...]

A child inherits the exception ports of its parent. A program that a signal
ends keeps its status. On other systems this does nothing.
"""

import ctypes
import os
import sys

# <mach/exception_types.h>
EXC_MASK_CORPSE_NOTIFY = 1 << 13
EXCEPTION_DEFAULT = 1


def disable():
    if sys.platform != "darwin":
        return
    system = ctypes.CDLL(None)
    task = ctypes.c_uint32.in_dll(system, "mach_task_self_")
    no_port = no_thread_state = 0
    status = system.task_set_exception_ports(task, EXC_MASK_CORPSE_NOTIFY, no_port, EXCEPTION_DEFAULT, no_thread_state)
    if status != 0:
        raise OSError(f"task_set_exception_ports: kernel status {status}")


if __name__ == "__main__":
    disable()
    os.execvp(sys.argv[1], sys.argv[1:])
