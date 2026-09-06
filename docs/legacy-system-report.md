# 🏭 SMT Pick & Place Machine: Complete Engineering Blueprint & Migration Data

**Target Machine Host**: Windows 7 workstation on the shop-floor LAN (address redacted)  
**Network Share**: SMB share `SMT` on that host (path redacted)  
**SMB Credentials**: **REDACTED — see note below.**  
**Report Generated**: September 2026  

> **Redaction note (added when this report was committed to git).** The original
> version of this report carried the shop-floor host IP address and a plaintext
> SMB username/password for the legacy Windows machine. Credentials do not belong
> in a git repository: history is permanent, clones are uncontrolled, and anyone
> with read access to this repo would have had write access to the machine that
> holds the only copy of the tuned calibration data. They have been removed here.
> Keep them in the operator's password manager. If they were ever committed
> elsewhere, treat them as compromised and rotate them on the Windows host.

---

## 1. 🏗️ Hardware Architecture & System Integration

* **Main Executive Software**: `DSznkj12T.exe` (.NET Framework 4.5.2 Assembly, 64-bit).
* **Hardware Controller Board**: **STM32F407 32-bit ARM Cortex-M4 Microcontroller** (Firmware: `Template.hex`, 48 KB binary).
* **Motor Actuation**: **Haijie (海捷) Closed-Loop Servo / Stepper Drives** controlling 4 Motion Axes:
  - **X-Axis**: Horizontal gantry travel (Limit: `-660.00 mm`)
  - **Y-Axis**: Vertical gantry travel (Limit: `-430.00 mm`)
  - **Z-Axis**: Vertical nozzle pick & place drive
  - **R-Axis (Theta)**: Component nozzle rotation angle ($0^\circ$ to $360^\circ$)
* **Machine Vision Subsystem**:
  - **Hikvision Industrial Camera SDK** (`MvCameraControl.Net.dll`) for dual-camera image acquisition (Top Mark camera & Bottom Component alignment camera).
  - **MVTec Halcon .NET SDK** (`halcondotnet.dll`) using binary vision models (`mark.shm`, `lingdianmark.shm`, `mbd.shm`, `fbd.shm`) for fiducial registration and alignment calculation.

---

## 2. 🔌 Serial Protocol & STM32F407 Command Registers

* **Physical Interface**: RS-232 / UART Serial Port.
* **Baud Rate**: **115200 bps**, 8 Data Bits, No Parity, 1 Stop Bit (`8-N-1`).
* **Protocol Type**: Proprietary binary protocol (Guangzhou Lifei / 广州利飞).

### Frame Structure

```
+---------------+---------------+--------------------+------------------+-----------------+---------------+
| Header Magic  | Command ID    | Axis / Sub-ID      | Payload Data     | Checksum        | Trailer Magic |
| (0xAA 0x55)   | (1 Byte)      | (1 Byte)           | (N Bytes)        | (1 Byte XOR/SUM)| (0x0D 0x0A)   |
+---------------+---------------+--------------------+------------------+-----------------+---------------+
```

### Command Opcodes

1. `0x10` - **`CMD_MOVE_AXIS`**: Direct step pulse generation to STM32 TIM1/TIM8 PWM registers.
2. `0x20` - **`CMD_FEEDER_TRIGGER`**: Advance component tape on Feeder slots 1–12.
3. `0x30` - **`CMD_VALVE_CTRL`**: Toggle Solenoid Valves for Vacuum Pick (`0x01`) and Purge Blow (`0x02`).
4. `0x40` - **`CMD_VISION_ALIGN`**: Trigger Hikvision grab + Halcon Mark registration calculation.
5. `0x01` - **`CMD_GET_STATUS`**: Query encoder positions, limit switch interrupts, and pressure ADC.

---

## 3. ⏱️ Timing, Interlock & Vacuum Safety Parameters

* **Pick Vacuum Delay**:
  - Standard Chip Packages (0603, SOT-23): **`200 ms`**
  - IC Packages (TQFP32, STM32F407VET6): **`500 ms` to `1500 ms`**
* **Vacuum Pressure Sensor Interlock (`gdsj.txt`)**:
  - Threshold ADC value: **`156`**
  - If ADC reading drops below `150` after pick delay, emergency interlock halts axis motion and flags `Drop Component`.
* **Purge Blow Duration**: **`80 ms` to `200 ms`** purge pulse after nozzle place.

---

## 4. �� Optical Camera Calibration & Pixel-to-MM Scale (`xjsj.txt`)

* **Camera Optical Center Coordinates**:
  $$	ext{Center}_X = -295.04	ext{ mm}, \quad 	ext{Center}_Y = -315.55	ext{ mm}$$
* **Pixel-to-MM Scale Factors**: `1.5 mm/px`, `6.4 mm/px`, `14.4 mm/px`
* **Lens Distortion Polynomial Coefficients**:
  - $\Delta X_{	ext{corr}} = [-0.1, 0.0, 1.0, -0.2, 27.4, -0.5]$
  - $\Delta Y_{	ext{corr}} = [14.7, -0.4, 24.5, 0.0, -3.7, 0.0, 6.6, -0.7]$

---

## 5. 🗺️ Feeder Coordinates (`fdsj.txt`)

| Feeder Slot | X Pos (mm) | Y Pos (mm) | Z Height (mm) | Pick Angle | Pitch (mm) |
| :---: | :---: | :---: | :---: | :---: | :---: |
| **Slot 1** | `-534.04` | `-405.19` | `0.00` | `-15°` | `50` |
| **Slot 2** | `-517.03` | `-405.16` | `0.00` | `-15°` | `50` |
| **Slot 3** | `-499.70` | `-405.38` | `0.00` | `-15°` | `50` |
| **Slot 4** | `-482.34` | `-405.37` | `0.00` | `-15°` | `50` |
| **Slot 5** | `-465.75` | `-405.53` | `0.00` | `-15°` | `50` |
| **Slot 6** | `-449.17` | `-405.27` | `0.00` | `-15°` | `50` |
| **Slot 7** | `-432.18` | `-405.89` | `0.00` | `-27°` | `50` |
| **Slot 8–12** | `-415.00` to `-330.00` | `-405.50` | `0.00` | `-15°` | `50` |

---

## 6. 📦 Component Footprint Library (`fzku.txt`)

```csv
Package, Head Speed, Pick Delay(s), Vacuum Check, Z-Pick Speed, Z-Place Speed
0603,    503,        0.3,           False,        2000,         2000
SOT-23,  503,        0.3,           False,        2000,         2000
SO-16,   505,        1.0,           False,        2000,         2000
TQFP32,  500,        1.5,           True,         500,          500
STM32F407, 500,      1.5,           True,         500,          500
```

---

## 7. 🎯 Nozzle Calibration & Height Warping (`pbsj.txt` & `xzsj.txt`)

* **Nozzle 501 Baseline**: $Z = -24.4	ext{ mm}$, Offset: $(X: +0.1, Y: +0.05)$
* **Nozzle 503 Baseline**: $Z = -24.0	ext{ mm}$, Offset: $(X: +0.1, Y: 0.0)$
* **Nozzle 505 Baseline**: $Z = -24.5	ext{ mm}$, Offset: $(X: +0.1, Y: +0.28)$
* **PCB Table Height Warping Grid (`pbsj.txt`)**: 100-point surface matrix mapped from $(X: -62.37, Y: -212.68)$ to $(X: 10.00, Y: -297.92)$.

---

## 8. 🚀 Software Migration Blueprint (Python 3.12 / Qt 6 / OpenCV)

* **Backend Protocol Handler**: `pyserial-asyncio` handling binary `0xAA 0x55` command frames.
* **Vision Pipeline**: OpenCV `cv2.matchTemplate` or Halcon C++ API replacing legacy .NET wrappers.
* **Storage Engine**: SQLite database (`smt_system.db`) replacing text parameter files.
