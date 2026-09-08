# Firmware backup & restore path — STM32F407ZET6 (commissioning Gate 3)

Before the STM32 is ever re-flashed, its **current vendor firmware must be read out and
kept**, because that firmware is proprietary and is the only working control the machine
has. This is Gate 3 in [commissioning-gates.md](commissioning-gates.md): *a restore path
before erasing.* This note is that path, plus what a good backup must match.

## What we already know about the running image

We hold `Template.hex` (the vendor flash image; kept out of git — vendor code) and its flat
form `fw.bin`. Verified 2026-09:

| fact | value |
|---|---|
| flash region programmed | `0x08000000` – `0x0800BC8F`, **fully contiguous, no gaps** |
| size | **48272 bytes** (`0xBC90`) |
| entry point | `0x08000189` |
| initial SP / reset vector | `0x200086D0` / `0x0800019C` |
| calibration stored in flash? | **No** — nothing ≥ `0x08010000`; calibration lives in files, not flash |
| `fw.bin` vs `hex2bin(Template.hex)` | **byte-identical** |
| **md5 of the 48272-byte app image** | **`74023c1b2df8b993adf27f271232d0ce`** |

Consequence: a correct chip read-out should have its **first 48272 bytes match that md5**,
and **everything above `0x0800BC90` should be `0xFF`** (erased). If either differs, the
chip holds something `Template.hex` does not, and the **full read-out** — not `Template.hex`
— becomes the authoritative restore image.

## Hardware

ST-Link V2/V3 to the board's SWD header: **SWDIO, SWCLK, GND**, and **3V3** as voltage
reference. Power the board through its normal supply; use the ST-Link 3V3 pin only as
sense/reference (do not back-power the board from the probe). NRST optional but helps
`mode=UR` (connect-under-reset) when the running firmware is busy.

## Step 1 — connect and read protection FIRST (never erase blind)

STM32CubeProgrammer CLI (`STM32_Programmer_CLI`). Connect under reset and show option
bytes:

```
STM32_Programmer_CLI -c port=SWD mode=UR
STM32_Programmer_CLI -c port=SWD mode=UR -ob displ
```

Read `RDP` in the option-byte dump:

- `0xAA` = **Level 0**, readable → safe to back up. Proceed.
- `0xCC` = **Level 2**, locked permanently → cannot read or change; stop.
- anything else = **Level 1** → flash is readable **only after a mass-erase that wipes it**;
  a plain read returns zeros/garbage. **Stop and do not erase** — at Level 1 the only way
  to "unlock" destroys the firmware, and our `Template.hex` restore is only safe if it is
  proven to be the exact, complete image (it matches the app region, but confirm there is
  no protected bootloader first). Bring this back before going further.

## Step 2 — read out the flash (only if RDP is Level 0)

STM32F407ZET6 has **512 KB** flash. Read the whole thing so nothing is missed, and the app
region separately for the md5 check:

```
STM32_Programmer_CLI -c port=SWD mode=UR -r 0x08000000 0x80000 backup_full_512k.bin
STM32_Programmer_CLI -c port=SWD mode=UR -r 0x08000000 0xBC90  backup_app.bin
```

(Older ST tooling uses `-r32 <addr> <size> <file>`.) Also save the option bytes to a text
file for the record.

**Win7-friendly alternative:** the legacy *STM32 ST-LINK Utility* GUI — Target ▸ Connect
(it shows the RDP status), then File ▸ Save As to dump the read memory. Simpler than
CubeProgrammer on Windows 7.

## Step 3 — verify the backup

- `certutil -hashfile backup_app.bin MD5` → must equal
  **`74023c1b2df8b993adf27f271232d0ce`**. Match ⇒ the running firmware **is** `Template.hex`
  and our restore image is proven good.
- Confirm `backup_full_512k.bin` beyond offset `0xBC90` is all `0xFF`. If it is not, keep
  `backup_full_512k.bin` as the real restore image (it has content `Template.hex` lacks).
- Copy `backup_full_512k.bin` + the option-byte dump **off the machine** (SMB share, and
  into the repo's gitignored area) so the restore kit is not only on the one PC.

## Step 4 — restore (only if ever needed, later)

```
STM32_Programmer_CLI -c port=SWD -w backup_full_512k.bin 0x08000000 -v   # exact chip copy
# or, equivalently, the vendor hex:
STM32_Programmer_CLI -c port=SWD -w Template.hex -v
```

Restoring returns the machine to its factory-working firmware. Only after this backup
exists and is verified may any replacement firmware be flashed — and no replacement image
exists yet (see the firmware crate status: host-tested logic only, no bootable image).
