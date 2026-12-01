# Placement Studio – Enterprise Notes

The current `placement-studio.html` is a complete static UI. To make the vision and planner upgrades appear:

1. Add a new inspector section for Feeder Teach that calls `/api/teach/feeder/*`.
2. Add a Board Cycle panel that calls `/api/path/optimize` and displays estimated time.
3. Show Evidence badges next to each placement.
4. Connect the Import CSV button to also trigger board matching.

These changes turn the existing UI into the industrial operator console that uses the new architecture.
