' ==============================================================================
' SMT GANTRY HARDWARE INITIALIZATION & LOCK (ZMC303X AUTORUN PROGRAM)
' Firmware: ZMotion ZMC303X V4.34
' Hardware: Axis 0 = Head (X), Axis 1 = Master Gantry (Y1), Axis 2 = Slave Gantry (Y2)
' ==============================================================================

GLOBAL CONST X_AXIS   = 0
GLOBAL CONST Y1_AXIS  = 1
GLOBAL CONST Y2_AXIS  = 2

' ------------------------------------------------------------------------------
' 1. Configure Axis X (Axis 0 - SMT Head)
' ------------------------------------------------------------------------------
BASE(X_AXIS)
CANCEL(2)
ATYPE = 1              ' Physical pulse & direction mode
UNITS = 1              ' 1 pulse resolution (500 pulses/mm with Delta P1-44=128, P1-45=1)
SPEED = 250000         ' 500 mm/sec rapid travel
ACCEL = 1500000        ' High-performance acceleration
DECEL = 2000000        ' Sharp ABS braking (zero coasting)
FASTDEC = 3000000      ' Instant safety stop
SRAMP = 50             ' 50ms S-Curve filter for zero jerk

' ------------------------------------------------------------------------------
' 2. Configure Axis Y1 (Axis 1 - Master Gantry)
' ------------------------------------------------------------------------------
BASE(Y1_AXIS)
CANCEL(2)
ATYPE = 1              ' Physical pulse & direction mode
UNITS = 1              ' 1 pulse resolution (500 pulses/mm)
SPEED = 100000         ' Safe synchronized gantry travel speed (200 mm/sec)
ACCEL = 500000
DECEL = 1000000
FASTDEC = 2000000
SRAMP = 50

' ------------------------------------------------------------------------------
' 3. Configure Axis Y2 (Axis 2 - Slave Gantry)
' ------------------------------------------------------------------------------
BASE(Y2_AXIS)
CANCEL(2)
ATYPE = 1              ' Physical pulse & direction mode
UNITS = 1
SPEED = 100000
ACCEL = 500000
DECEL = 1000000
FASTDEC = 2000000
SRAMP = 50

' ------------------------------------------------------------------------------
' 4. PERMANENT HARDWARE GANTRY LOCK (FPGA Hard-Lock)
' ------------------------------------------------------------------------------
AXIS_MODE(Y2_AXIS) = 2        ' BIT1=1: Permanent lock maintain (never drops connect on limits/alarms)
CLUTCH_RATE(Y2_AXIS) = 1000000' Instant zero-delay electronic gear ratio
BASE(Y2_AXIS)
CONNECT(-1, Y1_AXIS)          ' FPGA Hardware Lock: Axis 2 tracks Axis 1 with -1:1 ratio

' ------------------------------------------------------------------------------
' 5. Enable Hardware Safety Watchdog
' ------------------------------------------------------------------------------
WDOG = 1                      ' Release safety cutoff, enable hardware pulse generators

PRINT "SMT Dual-Gantry (Axis 1 & 2) and Head (Axis 0) Initialized & Hard-Locked Successfully!"
