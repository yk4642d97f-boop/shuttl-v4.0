# ShuttlResultsUI test fixtures

The real-clip fixtures (`results_<match>_<clip>_{analysis,summary,movement_near,movement_far}.json`)
are produced by the Python reference pipeline, from `backend/`:

    python -m scripts.swift_fixtures.results_ui_sample --clip match2/video/1_04_04.mp4
    python -m scripts.swift_fixtures.results_ui_sample --clip match2/video/1_03_03.mp4

They need the TrackNetV2 Test split under `backend/ml/data/raw/shuttlecock_trajectory/` and the
detector weights under `backend/ml/weights/`, neither of which is distributed with this
repository. Without them the real-clip parity tests skip; every other test in the package runs
on synthetic analyses built in the test itself.
