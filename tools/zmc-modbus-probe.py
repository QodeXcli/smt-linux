#!/usr/bin/env python3
"""Read-only Modbus/TCP probe for the ZMC304X-1 motion controller.

Why this exists
---------------
The controller at 192.168.0.11 answers Modbus/TCP, and that is currently the only
way in.  A previous session read **two** registers and concluded the table was
empty; two registers are not a map.  This tool does the two things that actually
produce information:

1. ``sweep``  - walk each of the four read function codes across an address
   range and record, per address, whether the controller returns a value or a
   Modbus **exception**.  The boundary between "answers" and "illegal data
   address" *is* the register map.

2. ``snapshot`` / ``diff`` - dump every readable address to a file, change
   something physical, dump again, and compare.  Turning a motor shaft **by
   hand** (couplings open, drives unpowered) and diffing two snapshots is how
   the encoder feedback registers identify themselves - and they name which
   axis is which at the same time.

⚠ SAFETY
--------
This tool **only reads**.  Function codes 5/6/15/16 (write coil, write
register, write multiple) are deliberately not implemented, so it cannot
command anything.  Blind *writes* on a controller wired to three servo drives
could in principle command motion; when that day comes, do it with drive power
off and both Y couplings open - nothing on this machine detects gantry racking
(``docs/SAFETY-RESIDUALS.md``).

Usage
-----
    ./tools/zmc-modbus-probe.py sweep   192.168.0.11 --max 2048
    ./tools/zmc-modbus-probe.py snapshot 192.168.0.11 -o before.json
    # ... turn each motor shaft by hand ...
    ./tools/zmc-modbus-probe.py snapshot 192.168.0.11 -o after.json
    ./tools/zmc-modbus-probe.py diff before.json after.json

⚠ The sweep's boundary is **block-granular**: it reports the last block that read
cleanly, so with ``--block 64`` the true edge is within 64 addresses.  Re-run the
interesting range with ``--block 1`` to pin it exactly.

No third-party packages: raw sockets and the standard library only.
"""

from __future__ import annotations

import argparse
import json
import socket
import struct
import sys

# Modbus read function codes.  Writes are intentionally absent - see SAFETY.
FUNCTIONS = {
    1: ("coils", 2000),
    2: ("discrete_inputs", 2000),
    3: ("holding_registers", 125),
    4: ("input_registers", 125),
}

EXCEPTION_TEXT = {
    1: "illegal function",
    2: "illegal data address",
    3: "illegal data value",
    4: "slave device failure",
    6: "slave device busy",
}


class ModbusError(Exception):
    """The controller answered, but with a Modbus exception."""

    def __init__(self, code: int) -> None:
        super().__init__(f"exception {code} ({EXCEPTION_TEXT.get(code, 'unknown')})")
        self.code = code


class Client:
    """A minimal Modbus/TCP client: one socket, one transaction at a time."""

    def __init__(self, host: str, port: int = 502, unit: int = 1, timeout: float = 2.0) -> None:
        self.host, self.port, self.unit = host, port, unit
        self.sock = socket.create_connection((host, port), timeout=timeout)
        self.sock.settimeout(timeout)
        self._tid = 0

    def close(self) -> None:
        self.sock.close()

    def _txn(self, pdu: bytes) -> bytes:
        self._tid = (self._tid + 1) & 0xFFFF
        header = struct.pack(">HHHB", self._tid, 0, len(pdu) + 1, self.unit)
        self.sock.sendall(header + pdu)

        reply_header = self._recv_exactly(7)
        tid, proto, length, unit = struct.unpack(">HHHB", reply_header)
        if proto != 0:
            raise OSError(f"not Modbus/TCP: protocol id {proto}")
        body = self._recv_exactly(length - 1)
        if tid != self._tid:
            raise OSError(f"transaction id mismatch: sent {self._tid}, got {tid}")

        function = body[0]
        if function & 0x80:
            raise ModbusError(body[1])
        return body[1:]

    def _recv_exactly(self, n: int) -> bytes:
        buf = b""
        while len(buf) < n:
            chunk = self.sock.recv(n - len(buf))
            if not chunk:
                raise OSError("connection closed by controller")
            buf += chunk
        return buf

    def read(self, function: int, address: int, count: int) -> list[int]:
        """Read `count` items of `function` starting at `address`."""
        payload = self._txn(struct.pack(">BHH", function, address, count))
        byte_count = payload[0]
        data = payload[1 : 1 + byte_count]
        if function in (1, 2):
            bits = []
            for index in range(count):
                bits.append((data[index // 8] >> (index % 8)) & 1)
            return bits
        return list(struct.unpack(f">{byte_count // 2}H", data))


def sweep(client: Client, maximum: int, block: int) -> dict:
    """Walk every read function code and record where it stops answering."""
    result: dict[str, dict] = {}
    for function, (name, hard_max) in sorted(FUNCTIONS.items()):
        step = min(block, hard_max)
        readable, first_error = 0, None
        address = 0
        while address < maximum:
            count = min(step, maximum - address)
            try:
                client.read(function, address, count)
                readable = address + count
            except ModbusError as exc:
                first_error = {"address": address, "count": count, "reason": str(exc)}
                break
            except OSError as exc:
                first_error = {"address": address, "count": count, "reason": f"link: {exc}"}
                break
            address += count
        result[name] = {"function": function, "readable_up_to": readable, "stopped": first_error}
        stopped = first_error["reason"] if first_error else f"no stop below {maximum}"
        print(f"  {name:<18} fc={function}  readable 0..{readable - 1 if readable else -1}  ({stopped})")
    return result


def snapshot(client: Client, limits: dict, block: int) -> dict:
    """Dump every address the sweep found readable."""
    out: dict[str, dict[str, int]] = {}
    for name, info in limits.items():
        function, upper = info["function"], info["readable_up_to"]
        step = min(block, FUNCTIONS[function][1])
        values: dict[str, int] = {}
        address = 0
        while address < upper:
            count = min(step, upper - address)
            try:
                for offset, value in enumerate(client.read(function, address, count)):
                    values[str(address + offset)] = value
            except (ModbusError, OSError) as exc:
                print(f"  {name}: stopped at {address}: {exc}", file=sys.stderr)
                break
            address += count
        out[name] = values
        print(f"  {name:<18} captured {len(values)} addresses")
    return out


def diff(before: dict, after: dict) -> int:
    """Report every address whose value moved between two snapshots."""
    changes = 0
    for name in sorted(set(before) | set(after)):
        old, new = before.get(name, {}), after.get(name, {})
        moved = [
            (int(addr), old[addr], new[addr])
            for addr in sorted(set(old) & set(new), key=int)
            if old[addr] != new[addr]
        ]
        if not moved:
            continue
        changes += len(moved)
        print(f"\n{name}: {len(moved)} address(es) changed")
        for addr, was, now in moved:
            print(f"  [{addr:>5}]  {was:>6}  ->  {now:>6}   (delta {now - was:+})")
    if not changes:
        print("\nNothing changed between the two snapshots.")
        print("If a shaft was turned, no readable register tracks it - the encoder")
        print("feedback is not exposed over Modbus without a program on the controller.")
    return changes


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    for name in ("sweep", "snapshot"):
        p = sub.add_parser(name)
        p.add_argument("host")
        p.add_argument("--port", type=int, default=502)
        p.add_argument("--unit", type=int, default=1)
        p.add_argument("--block", type=int, default=64, help="addresses per request (default 64)")
        p.add_argument("--max", type=int, default=2048, dest="maximum")
        if name == "snapshot":
            p.add_argument("-o", "--out", required=True)

    p = sub.add_parser("diff")
    p.add_argument("before")
    p.add_argument("after")

    args = parser.parse_args()

    if args.command == "diff":
        with open(args.before) as fh:
            before = json.load(fh)
        with open(args.after) as fh:
            after = json.load(fh)
        return 0 if diff(before.get("values", before), after.get("values", after)) >= 0 else 1

    try:
        client = Client(args.host, args.port, args.unit)
    except OSError as exc:
        print(f"cannot reach {args.host}:{args.port} — {exc}", file=sys.stderr)
        return 1

    try:
        print(f"connected to {args.host}:{args.port} (unit {args.unit})\n")
        print("sweeping:")
        limits = sweep(client, args.maximum, args.block)
        if args.command == "sweep":
            print("\nThe 'readable up to' figures are the map. Run 'snapshot' next.")
            return 0
        print("\ncapturing:")
        values = snapshot(client, limits, args.block)
        with open(args.out, "w") as fh:
            json.dump({"host": args.host, "limits": limits, "values": values}, fh, indent=1)
        print(f"\nwritten to {args.out}")
        return 0
    finally:
        client.close()


if __name__ == "__main__":
    sys.exit(main())
