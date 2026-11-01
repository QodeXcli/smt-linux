# plc_probe: first-contact probe for the F3U48-30-16H clone PLC

**Status: NOT RUN ON THE TARGET.** The tool and its tests ran only against local loopback mock servers
written by the tool's author. No PLC and no GX Works2 existed where it was written. A passing test means
"the tool does what its author intended against a model", not "the board will answer". Parts that depend on
the clone's real behaviour are marked CLONE-DEPENDENT in the source.

Purpose: find out which Ethernet protocol the board speaks, before anything else is built on it. It records
what came back (hex), the latency and the connection behaviour. Nobody has those facts today. Evidence
background: `docs/HEAD-PLC.md`. Stdlib only. Written for Python 3.8 or newer, but it was only ever run on Python 3.13. Run with `python3 -I`.

## Read-only is an intention, not a guarantee

- The tool builds read requests only: Modbus FC01 to FC04, MC 1E subheader 00 and 01, MC 3E command 0401.
  There is no builder for any write, no Modbus FC05/06/0F/10, no MC write (1E 02/03, 3E 1401) and no remote
  RUN or STOP (1E 13/14). Every outgoing frame goes through one allow-list guard in one send function.
- That is a fact about the code, checked by the tests. It says nothing about the board. The firmware is
  undocumented, and firmware that misparses a read request may still misbehave. Treat the first run as risky.
- It runs only with `--confirm-all-disconnected`, and prints a banner every time.
- Only D and M devices are read, at address 0. X and Y are not built, because their octal numbering on this
  board is unknown.
- The target must be a literal private, loopback or link-local IPv4 address. No DNS names, no public hosts.
- It **never** talks to this machine's own boards: `192.168.1.116` (gantry), `192.168.2.116` (the head board this PLC
  replaces), `192.168.0.11` (ZMC) and the machine PC's addresses are refused even with `--confirm-all-disconnected`.
  There is no override. A mistyped `--host` must not send binary frames to a live vendor controller.
  The list is `MACHINE_ADDRESSES` in the source; add an address there when one is recorded.
- The laptop's machine-facing NIC must be disabled while the probe runs (see the bench card T9). A refused address is
  a safety net for a typo, not a substitute for that.

## Before you run it

1. A separate laptop, not the machine PC. Nothing from the seller is installed on it.
2. Every output wire, motor, driver, valve coil and sensor is disconnected from the PLC.
3. The laptop is cabled straight to the PLC on its own NIC. No router, no machine network.
4. You know the board's IP address and have set the laptop NIC to the same subnet. The tool does not find IPs.
5. Note the RUN/STOP switch position (`--note "switch=STOP"`). Results may differ between the two.

## Modes

All modes need `--host IP --confirm-all-disconnected`. Each saves `plc_probe_<mode>_<UTC time>.json` (never
replaces an older one) and a `.summary.txt` next to it, English then Persian. Add `--log PATH` to choose the name.
The JSON file is created **before** the run starts, so a bad path is found at once; if it cannot be created the tool
falls back to the system temp folder, and if nothing can be saved the whole result is printed on screen. The console
summary is printed before the files are saved.

| Mode | What it does |
|---|---|
| `discover` | TCP connect scan of 502, 5551, 6551, 5000, 5001, 1025, 8000, 9600 plus `--ports`. Frames go only to open ports that are 502, 5551 or 6551 (Modbus TCP and MC 1E, the ports of the clone class) or that you named with `--ports`; any other open default port is listed as "open but NOT probed", because it belongs to another protocol family (9600 is OMRON FINS). On each probed port, 15 read probes, one per **fresh** connection: Modbus FC03 (1 register at 0) and FC01 (8 coils at 0) with unit ids 1, 0, 255; MC 1E binary and ASCII, word D0 x1 and bit M0 x8, each **with** and **without** the trailing 00; MC 3E binary 0401 word D0 x1. Records hex, latency, whether the peer closed, any Modbus exception code. |
| `latency` | `--port P --frame NAME --count N --interval S`. Pass A sends N back-to-back reads, pass B sends N reads after random delays. Reports min, p50, p95, p99, max for each, and a scan-coupling verdict. |
| `connections` | `--port P --frame NAME --count K --hold S`. Opens connections 1..K one at a time, reads on all of them after each open (finds drops), holds them with periodic reads, then opens the (K+1)th. Reports how many were served, which one was refused, and which were dropped and when. |
| `udp-discover` | The same 15 probes as UDP datagrams to the same candidate ports (`--ports`, `--no-default-ports`). ICMP port unreachable ends that port. |

Frame names for `--frame` are the probe names in the JSON (for example `modbus-fc03-d0-u1`,
`mc1e-bin-word-d0-trailer`, `mc3e-bin-word-d0`). Use one that was `valid_reply` in discover.

Useful options: `--timeout`, `--connect-timeout`, `--settle` (pause before reconnecting; raise it if the board holds a
connection slot after you close), `--keep-going` (discover only, not advised), `--no-default-ports`, `--note`.

Exit codes: 0 finished, 2 refused or bad usage, 3 stopped early or saw a sign of trouble (read the log), 130 interrupted,
1 internal error (the log still holds what was gathered).

## What counts as a sign of trouble

discover stops everything at the first of these, and exits 3:

- After a probe, the board no longer accepts a TCP connection on a port that was open (it may have hung, restarted
  or hit a connection limit). The log records the outcome of the probe before it.
- A reply larger than 4096 bytes.

A close or a reset on a fresh connection is **recorded, not trouble**. Many stacks reply to any frame they do not
parse that way. Stopping on it would stop at the first foreign-protocol probe. If the board closes at once on
connect, nothing is sent to it at all.

## Frame layout status

| Layout | Status |
|---|---|
| Modbus TCP | PDU CONFIRMED (Modbus Application Protocol V1.1b3). MBAP header INFERRED from a secondary source. "Address 0 is D0 and M0" is a GUESS from another maker's clone map. |
| MC 3E binary | CONFIRMED against the SLMP manual read example for the request-data body only (`01 04 01 00 64 00 00 90 08 00`). Header and length bytes are builder-generated. 3E on an FX3U-class board is a GUESS, probably wrong. |
| MC 1E binary | **UNVERIFIED** reconstruction from manual text fragments. It probably lacks a fixed trailing `00` after the points byte. That is why both variants are always tried and labelled `trailer` and `notrailer`. |
| MC 1E ASCII | **UNVERIFIED**, weaker still: the text form of the device code and of the trailer are guesses. |

Consequences: a `valid_reply` shows a protocol exists on that port. It does **not** validate the address map. A
silent 1E probe is inconclusive, not a "no". If only one trailer variant answers, that is evidence about the real
layout; keep the hex. The reply layouts (1E subheader with bit 7 set, 1-byte end code) are INFERRED too.

## Reading the latency result

If the board serves requests only at the end of its scan (period T), back-to-back requests wait about T every time
(at least 80 percent of replies within 25 percent of one value) while randomly delayed requests wait 0..T (median about
T/2). The tool compares the two passes and says `likely`, `not_evident` or `inconclusive`. This is a **heuristic**, not a measurement of the scan.
A median near 40 ms or 200 ms can instead be a TCP delayed-ACK or Nagle effect on the board. Treat it as a hint
and keep the histograms in the JSON. If `--frame` is a 1E variant that leaves a stray byte on the stream, later
requests fail and the pass aborts after 3 consecutive errors.

## Tests

```
cd <worktree> && python3 -I -m unittest discover -s head-plc/tools -p 'test_*.py' -v
```

Offline, loopback only: Modbus, MC 1E (both trailer rules), MC 3E, UDP, close-at-once, never-answers, connection
limit (refuse and evict), listener that dies. They also scan every frame the tool can build, and the source file,
to prove only read opcodes exist. All mock reply layouts are the author's model.

## Limits

No evidence from the real board exists yet. This tool will not tell you the pulse engine, the output state at
STOP or power-up, or the retention. It is one step of gate G5 and nothing more. It is not a safety function.

## Quick start in Persian (شروع سریع)

این بخش برای hamed است. جمله‌ها ساده و کامل نوشته شده‌اند.

**هشدار:** «فقط خواندن» یک قصد است، نه یک تضمین. فریمور برد مستندات ندارد. اولین اجرا را با احتیاط انجام دهید.

### پیش از شروع

1. یک لپ‌تاپ جداگانه بردارید. از کامپیوتر خود ماشین استفاده نکنید.
2. همه سیم‌های خروجی PLC را جدا کنید. موتورها، درایورها، سیم‌پیچ شیرها و سنسورها هم باید جدا باشند.
3. لپ‌تاپ را با یک کابل شبکه مستقیم به PLC وصل کنید. روتر و شبکه ماشین نباید در مسیر باشد.
4. آدرس IP برد را از فروشنده بپرسید. این ابزار آدرس را پیدا نمی‌کند.
5. آدرس IP لپ‌تاپ را دستی در همان زیرشبکه برد تنظیم کنید.
6. Python 3 باید نصب باشد. چیز دیگری لازم نیست.
7. وضعیت کلید RUN و STOP را یادداشت کنید و با گزینه `--note` در log بنویسید.

### اجرا

پوشه `head-plc/tools` را در ترمینال باز کنید. در همه دستورها به جای `192.168.77.18` آدرس واقعی برد را بنویسید.
این آدرس فقط یک مثال است و به ماشین مربوط نیست. آدرس‌های `192.168.1.116` و `192.168.2.116` مال بردهای خود ماشین هستند و ابزار آن‌ها را همیشه رد می‌کند.
پیش از اجرا کارت شبکه‌ای را که به شبکه ماشین وصل است غیرفعال کنید.
روی Windows به جای `python3` بنویسید `py -3`.

1. پیدا کردن پروتکل:
   `python3 -I plc_probe.py discover --host 192.168.77.18 --confirm-all-disconnected`
2. اندازه‌گیری سرعت پاسخ، با پورت و فریمی که در مرحله اول پاسخ معتبر داد:
   `python3 -I plc_probe.py latency --host 192.168.77.18 --port 502 --frame modbus-fc03-d0-u1 --confirm-all-disconnected`
3. شمردن اتصال‌های همزمان:
   `python3 -I plc_probe.py connections --host 192.168.77.18 --port 502 --count 4 --confirm-all-disconnected`
4. آزمایش UDP:
   `python3 -I plc_probe.py udp-discover --host 192.168.77.18 --confirm-all-disconnected`

بدون گزینه `--confirm-all-disconnected` ابزار کار نمی‌کند. این گزینه یعنی شما مطمئن هستید که همه چیز از PLC جدا است.

### بعد از اجرا

- هر اجرا دو فایل می‌سازد: یک فایل log با پسوند json و یک فایل summary.txt.
- فایل summary.txt را با Notepad یا VS Code باز کنید. ترمینال Windows فارسی را درست نشان نمی‌دهد.
- هر دو فایل را برای پروژه بفرستید. چیزی را پاک یا ویرایش نکنید.
- پاسخ معتبر یعنی آن پروتکل روی آن پورت هست. این به معنی درست بودن نقشه آدرس‌ها نیست.
- اگر برای 1E هیچ پاسخی نیامد، نتیجه قطعی نیست، چون ساختار فریم 1E هنوز تأیید نشده است.
- اگر ابزار نوشت «نشانه مشکل دیده شد»، دست نگه دارید و دوباره اجرا نکنید. فایل log را برای پروژه بفرستید.
