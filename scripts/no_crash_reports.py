#!/usr/bin/env python3
"""Make no macOS crash report for this process and its children.

Usage: python3 scripts/no_crash_reports.py PROGRAM [ARGUMENT...]

macOS asks the crash port of a process before it makes a report, and a live
process must answer. A keeper process answers for this process and for each
child, which inherits the port. A program that a signal ends keeps its status.
macOS removes the port from a program that Apple signed, such as /bin/sh, but
not from the children of that program.
On other systems this does nothing.
"""

import ctypes
import os
import struct
import sys
import traceback

# <mach/exception_types.h>
EXC_MASK_CRASH = 1 << 10
EXCEPTION_DEFAULT = 1
MACH_EXCEPTION_CODES = 0x80000000
# <mach/port.h>, <mach/message.h>, <mach/notify.h>
MACH_PORT_NULL = 0
MACH_PORT_RIGHT_RECEIVE = 1
MACH_MSG_TYPE_MOVE_SEND_ONCE = 18
MACH_MSG_TYPE_COPY_SEND = 19
MACH_MSG_TYPE_MAKE_SEND = 20
MACH_MSG_TYPE_MAKE_SEND_ONCE = 21
MACH_SEND_MSG = 1
MACH_RCV_MSG = 2
MACH_RCV_TIMEOUT = 0x100
MACH_NOTIFY_NO_SENDERS = 70
# mach_exception_raise of <mach/mach_exc.defs>. The id of a reply is 100 more.
EXCEPTION_RAISE = 2405

HEADER = struct.Struct("=5Ii")  # mach_msg_header_t: bits, size, remote port, local port, voucher, id
PORTS = struct.Struct("=I" + "I8x" * 2)  # the count of the descriptors, then the thread and the task
NDR = struct.Struct("=8s")
REPLY = struct.Struct(HEADER.format + "8si")  # the header, the NDR record, the return code


class Mach:
    def __init__(self):
        self.system = ctypes.CDLL(None)
        self.task = ctypes.c_uint32.in_dll(self.system, "mach_task_self_")

    def call(self, name, *args):
        status = getattr(self.system, name)(*args)
        if status != 0:
            raise OSError(f"{name}: kernel status {status:#x}")

    def receive_port(self):
        port = ctypes.c_uint32()
        self.call("mach_port_allocate", self.task, MACH_PORT_RIGHT_RECEIVE, ctypes.byref(port))
        self.call("mach_port_insert_right", self.task, port, port, MACH_MSG_TYPE_MAKE_SEND)
        return port.value

    def drop(self, port):
        self.call("mach_port_deallocate", self.task, port)

    def send(self, message):
        self.call("mach_msg", message, MACH_SEND_MSG, len(message), 0, 0, 0, 0)

    def receive(self, port, timeout=None):
        message = ctypes.create_string_buffer(1024)
        option = MACH_RCV_MSG if timeout is None else MACH_RCV_MSG | MACH_RCV_TIMEOUT
        self.call("mach_msg", message, option, 0, len(message), port, int((timeout or 0) * 1000), 0)
        return message

    def set_crash_port(self, port):
        self.call("task_set_exception_ports", self.task, EXC_MASK_CRASH, port,
                  ctypes.c_int32(EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES), 0)

    def crash_port(self):
        masks, count, port = ctypes.c_uint32(), ctypes.c_uint32(1), ctypes.c_uint32()
        behavior, flavor = ctypes.c_int32(), ctypes.c_int32()
        self.call("task_get_exception_ports", self.task, EXC_MASK_CRASH, ctypes.byref(masks), ctypes.byref(count),
                  ctypes.byref(port), ctypes.byref(behavior), ctypes.byref(flavor))
        return port.value


def answer_crashes(mach, port):
    """Accept each crash until no process has the port."""
    while True:
        message = mach.receive(port)
        _, _, sender, _, _, message_id = HEADER.unpack_from(message)
        if message_id == MACH_NOTIFY_NO_SENDERS:
            return
        if message_id != EXCEPTION_RAISE:
            continue
        _, thread, task = PORTS.unpack_from(message, HEADER.size)
        ndr, = NDR.unpack_from(message, HEADER.size + PORTS.size)
        mach.send(REPLY.pack(MACH_MSG_TYPE_MOVE_SEND_ONCE, REPLY.size, sender, 0, 0, message_id + 100, ndr, 0))
        mach.drop(thread)
        mach.drop(task)


def keep(mach):
    """Send a new port to the parent process, then answer the crashes that arrive at it."""
    # Of the port rights of the parent, a fork copies the exception ports only.
    parent = mach.crash_port()
    mach.set_crash_port(MACH_PORT_NULL)
    port = mach.receive_port()
    previous = ctypes.c_uint32()
    mach.call("mach_port_request_notification", mach.task, port, MACH_NOTIFY_NO_SENDERS, 0,
              port, MACH_MSG_TYPE_MAKE_SEND_ONCE, ctypes.byref(previous))
    bits = MACH_MSG_TYPE_COPY_SEND | MACH_MSG_TYPE_MAKE_SEND << 8
    mach.send(HEADER.pack(bits, HEADER.size, parent, port, 0, 0))
    mach.drop(port)
    # A reader of the output of the parent waits until no process holds it.
    for fd in os.listdir("/dev/fd"):
        try:
            os.close(int(fd))
        except OSError:
            pass
    answer_crashes(mach, port)


def disable():
    if sys.platform != "darwin":
        return
    mach = Mach()
    answers = mach.receive_port()
    mach.set_crash_port(answers)
    child = os.fork()
    if child == 0:
        try:
            # The keeper is no child of the program, and no signal to the group of the program ends it.
            os.setsid()
            if os.fork() == 0:
                keep(Mach())
        except BaseException:
            traceback.print_exc()
        finally:
            os._exit(0)
    os.waitpid(child, 0)
    message = mach.receive(answers, timeout=60)
    mach.set_crash_port(HEADER.unpack_from(message)[2])


def reports_of(name):
    """The crash reports of the program `name`, which macOS writes some seconds after the crash."""
    import pwd  # Windows has no such module.
    # The reporter of the login user ignores $HOME. The reporter of the system writes below /Library.
    homes = [pwd.getpwuid(os.getuid()).pw_dir, "/"]
    folders = [os.path.join(home, "Library", "Logs", "DiagnosticReports") for home in homes]
    return [os.path.join(folder, entry) for folder in folders if os.path.isdir(folder)
            for entry in os.listdir(folder) if entry.startswith(name + "-")]


if __name__ == "__main__":
    disable()
    os.execvp(sys.argv[1], sys.argv[1:])
