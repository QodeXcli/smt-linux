#!/usr/bin/env python3
"""loopback_only.py: importing this module keeps the importing test process on loopback (regression review, group sidecar, rank 40).

    import loopback_only          # noqa: F401  (the import is the whole use)

The import installs net_guard (head-plc/host/net_guard.py) on socket.socket: from then on a connect, connect_ex, sendto or sendmsg aimed at
a non-loopback IP literal raises NonLoopbackAddress before a byte leaves. Installing is idempotent, so any number of test modules may import
this one in one process.

THE EXIT CHECK (re-review of fix chain 2, item 14). The import also registers net_guard's atexit function. A refusal that nothing expected
(not made inside `with net_guard.expected_refusals():` by the test's own thread) makes the process print it to stderr and end with exit code
70, whatever the tests said: the guard's exception is an AssertionError, which a worker's broad `except Exception` swallows (HeadLink._run_link
does), and a test that only checks "nothing was written" would otherwise pass over it. test_net_guard.py runs the check in fresh interpreters.

THE RULE. Every test_*.py or gen_*.py file under head-plc/ that can open a socket (it imports socket, imports a module that does, or loads one
by path) imports this module, directly or through another test module that does. test_net_guard.py scans for a file that does not, and for a
production module that imports this one or net_guard, which must never happen: plc_link.py is the transport that the sidecar and the bench
tools use against the real PLC address under plc-bench, and a guard installed by its import would refuse that connection.

NOT A SAFETY FUNCTION. It keeps Python tests on loopback and does not make a test safe to run against hardware; a subprocess is guarded only
by the refusal before it starts (net_guard.require_loopback). The standing residuals are unchanged: the E-stop is single-channel and needs a
person, and nothing stops this machine automatically except software that may itself have failed.
"""
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))
if _HERE not in sys.path:
    sys.path.insert(0, _HERE)

import net_guard  # noqa: E402 (needs this directory on sys.path)

net_guard.install()
net_guard.install_exit_check()
