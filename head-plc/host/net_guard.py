#!/usr/bin/env python3
"""net_guard.py: a test-only guard that makes any attempt to reach a non-loopback address fail loudly (combined review, group sidecar,
item 17).

WHY. docs/SAFETY-RESIDUALS.md keeps one standing rule for the tests: nothing is sent to a machine address (the head board
192.168.2.116, the gantry board 192.168.1.116, the ZMC, any PLC). A test that starts the real sidecar in plc-bench mode with --host
192.168.2.116 breaks it quietly: the sidecar's link worker connects to that address as soon as it is ready, and on the machine PC (whose
NIC is on 192.168.2.x) the SYN would go to the live vendor head controller. Nothing is wrong when the PC is not on that network, which is
why it went unseen.

WHAT IT DOES. Two things, both in the test process only:
  * require_loopback(host, what) raises NonLoopbackAddress unless `host` is a loopback IP literal (127.0.0.0/8, ::1). A name is refused too:
    only a literal can be proved loopback without a lookup. The test helper that starts the sidecar as a subprocess calls it first, so a
    sidecar is never started with a non-loopback --host. (A subprocess cannot be guarded from here, only refused before it starts.)
  * install() wraps socket.socket.connect, connect_ex, sendto and (where the platform has it; Windows has none) sendmsg, so that an IP
    socket aimed at a non-loopback destination raises NonLoopbackAddress before any byte leaves. AF_UNIX and socketpair() are not IP and
    pass through. A sendmsg with no address is a send on a connected socket, whose destination connect has already judged. The refusal is
    recorded in refused().
NonLoopbackAddress is an AssertionError, so a test that reaches for a machine address fails, and a broad `except Exception` that swallows
it is the one way it can be hidden (it is not an OSError, so the usual socket error handlers do not catch it).

THE EXIT CHECK (re-review of fix chain 2, item 14). That one way is real: the sidecar's own workers catch Exception (HeadLink._run_link
counts it as "link pass failed" and retries; QueuedWriter._settle catches too), so a test that starts them aimed at a machine address sees a
link that never comes up, and passes if it only checks that nothing was written. The guard did refuse, and refused() recorded it, but nothing
read the record. install_exit_check() (called by loopback_only, so by every test process that installs the guard) registers an atexit
function: when the process ends with a refusal that was not made on purpose, it prints each one (what, host, thread, file:line) to stderr
and ends the process with exit code NET_GUARD_EXIT (70), whatever the code was. "On purpose" is only what a test's own thread did inside
`with net_guard.expected_refusals():` (the guard's own tests do this); a refusal made by another thread is never excused by that block,
because a worker that swallows a refusal is exactly what the check exists to find. The check ends the process with os._exit because a
SystemExit raised in an atexit function is ignored. It runs after the non-daemon threads have been joined, so a worker that was still running
when the last test ended is counted. It is standard library only and test-only like the rest of this module; a production module never
imports it.

WHO INSTALLS IT. Test and generator modules only, and only by importing loopback_only (head-plc/host/loopback_only.py), which is the one
place that calls install(). A production module (plc_link.py, mock_plc.py, plc_bench.py, plc_probe.py, head_link_service.py) never imports
net_guard or loopback_only: plc_link is the transport the sidecar and the bench tools run against the real PLC address, and a guard
installed by its import would refuse that connection or have to be taken out to make it work. test_net_guard.py checks both rules.

WHAT IT IS NOT. It is not a safety function, it does not touch the machine, and it does not make a test safe to run against hardware: it
only keeps the Python tests on loopback. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and
nothing stops this machine automatically except software that may itself have failed; no external device monitoring, no guard interlock.
"""
import atexit
import contextlib
import ipaddress
import os
import socket
import sys
import threading

NET_GUARD_EXIT = 70             # EX_SOFTWARE: the exit code of a process that ended with a refusal that nobody expected

NON_LOOPBACK = "a test tried to reach %s (%s), which is not a loopback address; the tests send nothing to a machine address"

GUARDED = ("connect", "connect_ex", "sendto", "sendmsg")        # sendmsg: regression review rank 40; absent from socket.socket on Windows

_lock = threading.Lock()
_installed = {}
_exit_check = []                # holds one entry once install_exit_check() has registered the atexit function


class NonLoopbackAddress(AssertionError):
    """A test reached for an address that is not loopback."""


def is_loopback_host(host):
    """True only for a loopback IP literal. 'localhost' and every other name is refused: a name is not proved loopback without a lookup."""
    if isinstance(host, (bytes, bytearray)):
        host = bytes(host).decode("ascii", "replace")
    if not isinstance(host, str):
        return False
    try:
        return ipaddress.ip_address(host.strip()).is_loopback
    except ValueError:
        return False


class RefusalLog:
    """Every refusal, with the thread and the place that made it, and whether it was made on purpose. An entry is the list
    [what, host, thread ident, thread name, where, expected]. Entries are only appended, so an index taken at the start of a block still
    points at the same place when the block ends."""

    def __init__(self):
        self._lock = threading.Lock()
        self._entries = []

    def add(self, what, host, where=""):
        thread = threading.current_thread()
        with self._lock:
            self._entries.append([what, host, threading.get_ident(), thread.name, where, False])

    def all(self):
        """The (what, host) pairs refused so far, oldest first, expected or not."""
        with self._lock:
            return [(e[0], e[1]) for e in self._entries]

    def _unexpected_entries(self):
        with self._lock:
            return [e for e in self._entries if not e[5]]

    def unexpected(self):
        """The (what, host) pairs that were not made on purpose, oldest first."""
        return [(e[0], e[1]) for e in self._unexpected_entries()]

    @contextlib.contextmanager
    def expecting(self):
        """Inside this block, a refusal made by THIS thread is on purpose. A refusal made by another thread is not, however long the block
        lasts: the exit check exists to find a worker that swallowed one. Blocks nest, and the marking survives an exception."""
        me = threading.get_ident()
        with self._lock:
            start = len(self._entries)
        try:
            yield
        finally:
            with self._lock:
                for entry in self._entries[start:]:
                    if entry[2] == me:
                        entry[5] = True

    def report(self):
        """Empty when every refusal was on purpose; otherwise the text the exit check prints."""
        entries = self._unexpected_entries()
        if not entries:
            return ""
        lines = ["NET GUARD: %d refusal(s) that no test expected. A test, or a worker it started, reached for an address that is not loopback."
                 % len(entries),
                 "The guard refused each before any byte left; something may have swallowed the exception (a broad `except Exception`):"]
        for entry in entries:
            lines.append("  %s -> %s  (thread %s, %s)" % (entry[0], entry[1], entry[3], entry[4] or "place unknown"))
        lines.append("A test that refuses on purpose does so inside `with net_guard.expected_refusals():`. Exit code %d." % NET_GUARD_EXIT)
        return "\n".join(lines) + "\n"


_log = RefusalLog()


def _where():
    """file:line (function) of the first frame outside this module: the code that reached for the address."""
    here = os.path.normcase(os.path.abspath(__file__))
    frame = sys._getframe(1)
    while frame is not None:
        if os.path.normcase(os.path.abspath(frame.f_code.co_filename)) != here:
            return "%s:%d (%s)" % (os.path.basename(frame.f_code.co_filename), frame.f_lineno, frame.f_code.co_name)
        frame = frame.f_back
    return ""


def require_loopback(host, what="a test"):
    """Raises NonLoopbackAddress unless `host` is a loopback IP literal. The refusal is recorded first (refused(), and the exit check)."""
    if not is_loopback_host(host):
        _log.add(what, host, _where())
        raise NonLoopbackAddress(NON_LOOPBACK % (repr(host), what))


def refused():
    """The (what, host) pairs refused so far, oldest first, expected or not."""
    return _log.all()


def unexpected_refusals():
    """The (what, host) pairs refused so far that were not made on purpose: what the exit check looks at."""
    return _log.unexpected()


def expected_refusals():
    """`with net_guard.expected_refusals():` marks the refusals that the CALLING THREAD makes inside the block as on purpose. Use it only in a
    test of the guard itself; a refusal by any other thread is never excused."""
    return _log.expecting()


def _at_exit():
    text = _log.report()
    if not text:
        return
    for stream in (sys.stdout, sys.stderr):
        try:
            stream.flush()
        except Exception:
            pass
    try:
        sys.stderr.write(text)
        sys.stderr.flush()
    except Exception:
        pass
    os._exit(NET_GUARD_EXIT)


def install_exit_check():
    """Registers the atexit function that ends the process with NET_GUARD_EXIT when a refusal was not on purpose. Safe to call again."""
    with _lock:
        if _exit_check:
            return
        _exit_check.append(_at_exit)
    atexit.register(_at_exit)


def exit_check_installed():
    with _lock:
        return bool(_exit_check)


def _ip_destination(sock, address):
    """The host of an IP destination, or None for anything else (AF_UNIX paths pass through)."""
    family = getattr(sock, "family", None)
    if family not in (socket.AF_INET, getattr(socket, "AF_INET6", -1)):
        return None
    if isinstance(address, tuple) and address:
        return address[0]
    return None


def guard_class(cls):
    """Wraps the methods of GUARDED that `cls` has (a socket class, or a stand-in with the same methods in a test of the guard). Returns
    the originals so that a test can put them back. A method the class lacks is skipped, as sendmsg is on Windows."""
    originals = {}

    def make(name, original):
        def guarded(self, *args, **kwargs):
            if name == "sendto":
                address = args[-1] if args else None        # sendto(data, address) or sendto(data, flags, address)
            elif name == "sendmsg":
                address = args[3] if len(args) > 3 else kwargs.get("address")      # sendmsg(buffers, ancdata, flags, address)
            else:
                address = args[0] if args else None
            host = _ip_destination(self, address)
            if host is not None:
                require_loopback(host, "socket.%s" % name)
            return original(self, *args, **kwargs)
        guarded.__name__ = name
        guarded.__qualname__ = "net_guard." + name
        return guarded

    for name in GUARDED:
        original = getattr(cls, name, None)
        if original is None:
            continue
        originals[name] = original
        setattr(cls, name, make(name, original))
    return originals


def install():
    """Guards the real socket class, once. Safe to call again."""
    with _lock:
        if _installed:
            return
    originals = guard_class(socket.socket)
    with _lock:
        _installed.update(originals)


def uninstall():
    with _lock:
        originals = dict(_installed)
        _installed.clear()
    for name, original in originals.items():
        setattr(socket.socket, name, original)


def installed():
    with _lock:
        return bool(_installed)


def installed_names():
    """The names of the socket.socket methods that install() wrapped, sorted. Empty before install(). 'sendmsg' is missing where the
    platform has none."""
    with _lock:
        return sorted(_installed)
