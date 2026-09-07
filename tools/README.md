# Analysis tools

Reproduce the findings in `docs/firmware-findings.md` from the artefacts in `legacy/`.

```
python3 -m venv venv && ./venv/bin/pip install capstone
python3 tools/hex2bin.py legacy/workspace_smt/Template.hex fw.bin
./venv/bin/python tools/fw_timers.py      # timer/peripheral register usage
./venv/bin/python tools/fw_pinmap.py      # GPIO pin map: STEP pins, inputs, level outputs
./venv/bin/python tools/fw_inputs.py      # every GPIO input read + its polarity test
./venv/bin/python tools/fw_disasm.py 0x08001871   # disassemble one function
python3 tools/dotnet_metadata.py legacy/workspace_smt/DSznkj12T.exe fields.json
```

`fw_*.py` expect `fw.bin` in the working directory.

`dotnet_metadata.py` parses the .NET metadata tables of the legacy application. Its
field names are obfuscated and useless, but the TypeRef table is not — external type
names must match the framework, which is how `System.Net.Sockets.UdpClient` and the
absence of `System.IO.Ports` were established.
