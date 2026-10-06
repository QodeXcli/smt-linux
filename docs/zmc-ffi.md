# The `ZMC` FFI binding — `smt-zmc-ffi`

**Status: written against `zmotion.h`, compiled for `x86_64-pc-windows-msvc`, never run
against a controller.** Date: 2026-10-05.

`smt_link::zmc` was written against a one-method trait on purpose: everything this project
asks a `ZMC304X-1` to do is one ZBasic command string and one reply. This crate is that
trait's real backend.

| file | holds |
|---|---|
| `smt-zmc-ffi/src/raw.rs` | the four `extern` declarations, each with its line in `zmotion.h` |
| `smt-zmc-ffi/src/error.rs` | the vendor error-code table, and what a failure means for the machine |
| `smt-zmc-ffi/src/console.rs` | `ZmcLiveConsole` — the safe wrapper and the `ZmcConsole` impl (64-bit Windows) |
| `smt-zmc-ffi/src/stub.rs` | the uninhabited stand-in everywhere else, so Linux still type-checks the live path |

## Why this is a crate of its own

The workspace sets `unsafe_code = "forbid"`, and that stays true of every other crate.
`smt-zmc-ffi/Cargo.toml` deliberately does **not** write `[lints] workspace = true`: it
reproduces every workspace lint, overrides `unsafe_code`, and adds
`unsafe_op_in_unsafe_fn = "deny"`.

The whole `unsafe` surface of this project is four `extern` declarations and five call
sites, each with a `// SAFETY:` comment. `cargo clippy --workspace` still forbids `unsafe`
everywhere else, and a reviewer auditing the FFI has one directory to read.

## ✓ The provenance: the header, in two steps on 2026-10-05

`docs/zmotion-dll-findings.md` recorded two blockers against the first `zmotion.dll` the
owner sent: it was **32-bit**, and it carried **no type information at all** (232 exports,
zero C++-mangled, zero `__stdcall` `@N` decoration, no `.pdb`). Under
`docs/MOTION-CONTROLLER-SELECTION.md` §14 — *"Do not reconstruct signatures from `nm`. The
headers, or nothing."* — no binding could be written.

Both closed the same day:

| blocker | closed by |
|---|---|
| 32-bit only | a **64-bit** `zmotion.dll` — `4.8.6.64`, `PE32+ x86-64`, md5 `73a60f37fe0ff9befd8441ed611f2313`, 229 `ZMC_*` exports, all undecorated |
| no signatures | **`zmotion.h` itself** — 1681 lines, `ZMCDLL 外部接口函数`, GB2312-encoded, wrapped in `extern "C"` |

✓ §14's rule is satisfied as written rather than approximated. The header is kept at
`/mnt/project-files/zmotion-sdk/zmotion.h` with a UTF-8 transcoding beside it, and is not
vendored into this repository.

The header's typedefs fix every width in the binding:

```c
typedef  void* ZMC_HANDLE;                 // line 86
typedef unsigned int   uint32;
typedef signed   int   int32;
#define ZMC_DEFAULT_TIMEOUT   5000
```

The four declarations, with their header lines:

```c
int32 __stdcall ZMC_OpenEth(char *ipaddr, ZMC_HANDLE *phandle);                   // 230
int32 __stdcall ZMC_Close(ZMC_HANDLE handle);                                     // 295
int32 __stdcall ZMC_SetTimeOut(ZMC_HANDLE handle, uint32 timems);                 // 303
int32 __stdcall ZMC_DirectCommand(ZMC_HANDLE handle, const char *pszCommand,
                                  char *psResponse, uint32 uiResponseLength);     // 469
```

⚠ The header writes `__stdcall` everywhere. On **x86-64 Windows there is one calling
convention**, so the binding's `extern "C"` is that same ABI. A 32-bit host would have to
honour `__stdcall` literally, and the crate refuses at compile time to build for one.

### Why only four, out of hundreds

Everything `smt_link::zmc` asks a controller to do is one command string and one reply, so
the typed surface is a handle, two `char*` and a length. The header offers hundreds of
calls with `float*` and struct out-parameters; none is declared, because none is needed.

⚠ **`ZMC_ExecuteNoAck` (header line 424) is deliberately not declared.** It returns before
the controller has confirmed anything. A stop that is not acknowledged is not a stop, and
`smt_link::stop` records a failed send as *unknown* precisely so that distinction
survives. Leaving it out makes the rule unreachable rather than remembered.

## Linking: no vendor `.lib` is needed

`#[link(name = "zmotion", kind = "raw-dylib")]` builds the import table from the
declarations themselves, so nothing has to be present at **build** time. At **run** time
the executable needs a 64-bit `zmotion.dll` beside it.

⚠ The DLL is not vendored here. Copy it from the vendor's SDK onto the machine PC.

## `smt zmc-probe` — the only live thing this software can honestly do today

```
smt --config smt.toml zmc-probe --address 192.168.0.11 --timeout-ms 2000
```

It sends `?*VERSION` and fifteen parameters on each of four axes, and prints each string
beside the reply. Nothing it sends is motive, and a test asserts that over the whole
transcript.

Run it for two reasons:

1. **The grammar diff.** `docs/zmc-motion.md`'s commissioning list opens by requiring every
   command string to be diffed against `ZDevelop`'s own terminal, because the ZBasic
   grammar here was checked against Zmotion's published documentation rather than quoted
   from a manual in this repository. This is that diff, from the real binary over the real
   library.
2. **It answers what `LivePermit` is waiting on**: `ATYPE`, `UNITS`, the soft limits as the
   controller actually holds them, and whether `FWD_IN` / `REV_IN` / `DATUM_IN` are
   defined.

On a Linux host it prints the refusal and names what is missing, rather than failing to
build:

```
ZMC PROBE (read-only — every command below is a query)
  controller: 192.168.0.11
  ⛔ not linked: this build cannot command a ZMC: it needs a 64-bit Windows host with
     zmotion.dll beside the binary. The dry run works here.
```

## ⚠ What is still not done, and is not hidden

- **No live-motion subcommand.** `LivePermit` gates motion on a measured pulses/mm, a
  confirmed axis map, Y gears proven identical and a named operator's acknowledgement.
  `CLAUDE.md` records the scale as unmeasured and racking as undetected, so such a command
  would refuse on every run today. The probe answers those questions; it does not bypass
  the gate.
- **The binding has never spoken to a controller.** It compiles for Windows from Linux;
  that is all that is proven.
- ⚠ **A still host is not a still machine.** A controller already running a stored `BAS`
  program moves regardless of what this host sends.
- ⚠ A non-zero return from `ZMC_DirectCommand` becomes `ZmcConsoleError::LinkFailed`, whose
  documented meaning is **"the command may or may not have run"**. For a move that means
  the position is unknown, not unchanged.
- ⚠⚠ **The residuals stand**: single-channel safety wiring, no external device monitoring,
  no guard interlock, and the E-stop needs a person. `SafetyResidual::AS_BUILT` is
  unchanged by this work. See `docs/SAFETY-RESIDUALS.md` (2026-10-05, fourth).

## ⚠ One disagreement with the vendor's own C# wrapper, and why the header still wins

The owner also supplied Zmotion's own `Zmcaux.cs` (namespace `cszmcaux`, 3746 lines, 327
`[DllImport]`s, md5 `ce474a7dcb4816876e967ddad2bd1908`). It routes **324 of its 327 calls
through `zauxdll.dll`** and only three (`ZMC_GetState`, `ZMC_ReadMessage`,
`ZMC_ExecuteGetReceive`) through `zmotion.dll`. So the vendor's preferred path for a C#
application is the auxiliary library.

This binding stays on `zmotion.dll` anyway, for two reasons that are specific to what it
needs:

1. All four functions are declared in **`zmotion.h`**, the primary source §14 asks for,
   and all four are exported, undecorated, by the 64-bit `zmotion.dll` — checked against
   its export table. The `ZAux_*` equivalents are available only as a C# transcription.
2. `ZMC_*` lives in `zmotion.dll` alone, so the executable needs **one** DLL beside it
   instead of `zauxdll.dll` plus the `zmotion.dll` it depends on.

✓ The transcription agrees with the header where they overlap — `ZAux_DirectCommand` and
`ZMC_DirectCommand` take the same handle, the same two `char*` and the same length — which
is a cross-check, not a coincidence.

## The ZMotionSDK repository, and what it was good for

<https://github.com/lejoyke/ZMotionSDK> (owner-supplied, head `dcc2929`) carries a C#
wrapper, a 64-bit `zauxdll.dll` (`2.1.1.0`) and a 64-bit `zmotion.dll` (`4.8.6.62`). Its
`src/ZMotionSDK/Zmcaux.cs` is a transcription of **`zmcaux.h`** — the *auxiliary* library's
header — with 327 `[DllImport]` declarations.

The binding was written against it first and then **rewritten against `zmotion.h`** when
the header arrived minutes later. The header wins for two reasons: it is the primary
source §14 asks for, and `ZMC_*` lives in `zmotion.dll` alone, so the executable needs one
DLL beside it instead of two. The repository stays useful as a cross-check — the `ZAux_*`
declarations agree with the header on the handle, the two `char*` and the length — and as
the place a 64-bit DLL came from.
