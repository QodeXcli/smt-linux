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

WHO INSTALLS IT. Test and generator modules only, and only by importing loopback_only (head-plc/host/loopback_only.py), which is the one
place that calls install(). A production module (plc_link.py, mock_plc.py, plc_bench.py, plc_probe.py, head_link_service.py) never imports
net_guard or loopback_only: plc_link is the transport the sidecar and the bench tools run against the real PLC address, and a guard
installed by its import would refuse that connection or have to be taken out to make it work. test_net_guard.py checks both rules.

WHAT IT IS NOT. It is not a safety function, it does not touch the machine, and it does not make a test safe to run against hardware: it
only keeps the Python tests on loopback. The standing residuals are unchanged: the E-stop is single-channel and needs a person, and
nothing stops this machine automatically except software that may itself have failed; no external device monitoring, no guard interlock.
"""
import ipaddress
import socket
import threading

NON_LOOPBACK = "a test tried to reach %s (%s), which is not a loopback address; the tests send nothing to a machine address"

GUARDED = ("connect", "connect_ex", "sendto", "sendmsg")        # sendmsg: regression review rank 40; absent from socket.socket on Windows

_lock = threading.Lock()
_refused = []
_installed = {}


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


def require_loopback(host, what="a test"):
    """Raises NonLoopbackAddress unless `host` is a loopback IP literal."""
    if not is_loopback_host(host):
        with _lock:
            _refused.append((what, host))
        raise NonLoopbackAddress(NON_LOOPBACK % (repr(host), what))


def refused():
    """The (what, host) pairs refused so far, oldest first."""
    with _lock:
        return list(_refused)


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
