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
' 4. NO gantry link and NO drive enable at power-up
' ------------------------------------------------------------------------------
' An earlier version linked Y2 to Y1 here (CONNECT(-1) with AXIS_MODE=2, "never drops on
' limits/alarms") and set WDOG=1, so the drives were energised the moment the controller
' booted, with nobody at the machine. That is removed. The Y2 link and WDOG=1 are applied by
' webui-server.ps1 only when the operator arms, and only after the Y2 direction has been
' verified (docs/HARDWARE-FINDINGS.md 3f). Racking is not detected by anything.
WDOG = 0

PRINT "SMT axes 0/1/2 configured. Drives NOT enabled, Y2 NOT linked - arm from the operator UI."
