# Legacy machine artefacts — cleaned archive

A copy of the SMT install folder from the machine's Windows 7 host, pulled 2026-09-05,
**with credentials removed** (see *Deviations* below). The originals live on a host that
is being retired; if it is wiped before the field measurements are taken, most of this
cannot be regenerated.

This branch is an **archive only**. It contains no crates and is **never to be merged**
into `main`.

| what | files |
|---|---|
| tuned parameters | `fdsj.txt` `pbsj.txt` `xzsj.txt` `xjsj.txt` `tpsj.txt` `slpsj.txt` `dqzb.txt` `gdsj.txt` `fzku.txt` `贴片机运行参数.txt` `xzbsj.txt` `dqh.txt` `buliaoqu.txt` |
| placement job | `lswj.txt` `tfwj.txt` |
| controller firmware | `Template.hex` — STM32F407, 47.1 KB at `0x08000000` |
| application | `DSznkj12T.exe` (obfuscated) + `DSznkj12T.pdb` (**not** obfuscated — real identifier names) |
| vision models | `*.shm` (Halcon shape models), `*.tup` (calibration matrices) |
| SDK redistributables | `halcondotnet.*`, `MvCameraControl.Net.*` |

`SHA256SUMS.md` is a manifest of every file **as archived here** (i.e. after the
deviations below), so this copy can be verified against itself.

## ⚠ Deviations from the original — this copy is NOT byte-identical

Two files were removed and four were edited. Nothing else was touched, and no numeric
machine data was altered anywhere.

| file | change | why |
|---|---|---|
| `dsznkj.bf` | **removed** | Contained only the software licence fingerprint — a credential with no archival value. Keep it offline if a vendor reinstall is ever needed. |
| `Uninstall.ini` | **removed** | Contained the Windows account name and path; no archival value. |
| `贴片机运行参数.txt` | licence fingerprint → `REDACTED-LICENCE-FINGERPRINT` | The rest of the file is tuned operating parameters worth keeping, so it was redacted rather than removed. |
| `dqzb.txt`, `lswj.txt`, `tfwj.txt` | account name → `REDACTED` | The name appears only inside a Windows **file path** string, not in any coordinate or parameter. Every numeric value is untouched. |

Each edit preserved the file's original encoding and byte-order mark (several of these
are UTF-16 LE), so the parsers read them exactly as before.

> A `git grep` over these files finds nothing, because git treats UTF-16 as binary. Any
> future secret scan of this archive must decode UTF-16 explicitly — that is how the
> licence fingerprint in `贴片机运行参数.txt` was missed on the first pass.

## Still missing from this archive

`dqzb.txt` names the last job the machine had open, on the operator's **Desktop** — a
path outside the `SMT` share, so it was never synced and is **not** here. The Desktop
needs copying before the host is decommissioned; see `docs/CAPTURE-GUIDE.md`.

`capture.pcapng` is likewise absent and cannot be taken from a file share at all: it
requires a live capture while the legacy software is still driving the machine.

## Not to be edited

`smt-migration/tests/fixtures/` on `main` holds a second, sanitised copy of the parameter
files that the migration tests run against. Both are ground truth for the rewrite;
neither should ever be "tidied up".
