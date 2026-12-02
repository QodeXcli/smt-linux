# Yamaha YSUP Feature Matrix

| # | قابلیت Yamaha | وضعیت | ماژول |
|---|----------------|--------|------|
| 1 | Path Optimization (GA/MMAS) | ✅ | smt-planner/path |
| 2 | Time Estimation | ✅ | smt-planner/path/estimator |
| 3 | Part Library | ✅ | smt-job/part_library |
| 4 | Setup Verification | ✅ | smt-job/setup_verification |
| 5 | Material Ledger + MSL | ✅ | smt-job/material_ledger |
| 6 | Feeder Setup | ✅ | smt-job/feeder_setup |
| 7 | Board Definition | ✅ | smt-job/board_definition |
| 8 | Alarm History | ✅ | smt-app/alarm_history |
| 9 | Nozzle Manager | ✅ | smt-app/nozzle_manager |
| 10 | Physical Reachability | ✅ | smt-planner/assignment |
| 11 | Traceability (T-TOOL) | ✅ | smt-job/traceability |
| 12 | Production Dashboard + OEE | ✅ | smt-app/dashboard |
| 13 | Remaining Counter + Alerts | ✅ | smt-job/remaining_counter |
| 14 | LED Rank Management | ✅ | smt-job/led_rank |
| 15 | Nozzle Health Check | ✅ | smt-app/nozzle_health |
| 16 | CSV Import | ✅ | smt-job/csv_import |
| 17 | Gerber/ODB++ Import | ✅ | smt-job/gerber_import |
| 18 | Offline Setup Navigation | ✅ | smt-job/offline_setup |
| 19 | All Image Tracer | ✅ | smt-vision/image_tracer |
| 20 | M2M Feedback (Printer/SPI/AOI) | ✅ | smt-supervisor/m2m_feedback |
| 21 | Auto Job Changeover | ✅ | smt-supervisor/job_changeover |
| 22 | Predictive Maintenance | ✅ | smt-app/predictive_maintenance |
| 23 | Remote Support | ✅ | smt-app/remote_support |
| 24 | Real-time Line Monitoring | ✅ | smt-supervisor/line_monitor |

**پوشش فعلی:** ۲۴/۲۴ = ۱۰۰%

تمام ماژول‌ها با `cargo check --workspace` کامپایل می‌شوند.
