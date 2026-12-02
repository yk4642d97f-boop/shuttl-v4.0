"""Contract consumed by ShuttlCore; the emitted fixture is also decoded by iOS tests."""
import json
import os
from pathlib import Path

import numpy as np
from tests.test_serialize import _analysis
from app.services.tracking.serialize import mobile_archive
from app.services.tracking.data_types import PlayerObservation

# iOS/Tests (MatchPipelineTests, RemoteAPITests) decode this file as the /analysis/archive body.
IOS_FIXTURE = Path(__file__).resolve().parents[2] / "iOS" / "Tests" / "Fixtures" / "cloud_archive.json"


def _archive_analysis():
    res = _analysis()
    res.meta.timestamps[2] = 0.034123456789  # VFR timing must not be rounded to nominal FPS.
    res.players = [PlayerObservation(10, 7, np.array([1, 2, 3, 4]), .9, 'near',
                                      np.array([-4, .5]), np.ones((17, 3)))]
    return res


def test_archive_preserves_timestamps_masks_camera_and_rich_reports():
    res = _archive_analysis()
    doc = json.loads(json.dumps(mobile_archive(res), allow_nan=False))
    assert doc['meta']['timestamps'][2] == 0.034123456789
    assert doc['track']['xy'][0] == [None, None]
    assert doc['track']['visible'] == res.track.visible.tolist()
    assert doc['track']['interpolated'] == res.track.interpolated.tolist()
    np.testing.assert_array_equal(doc['camera']['K'], res.camera.K)
    assert doc['players'][0]['foot_world'] == [-4, .5]
    assert 'keypoints' not in doc['players'][0]
    shot = doc['rallies'][0]['shots'][0]
    assert shot['shot_type'] == 'kill'
    assert shot['segment']['frames'] == list(range(10, 41))
    np.testing.assert_array_equal(shot['segment']['positions'], res.rallies[0].shots[0].segment.positions)
    assert shot['segment']['net_crossing_height'] == 1.9


def test_archive_preserves_optional_missing_analysis():
    res = _analysis()
    res.track = res.camera = None
    res.rallies = []
    doc = mobile_archive(res)
    assert doc['track'] is None and doc['camera'] is None and doc['rallies'] == []
    json.dumps(doc, allow_nan=False)


def test_ios_cloud_archive_fixture_is_what_the_backend_emits():
    """The iPhone tests decode exactly the archive this backend serves (a round-trip marker is
    added so the iOS side can tell it got the cloud document). Rewrite the fixture after a
    contract change with SHUTTL_WRITE_FIXTURES=1."""
    res = _archive_analysis()
    res.diagnostics = {**res.diagnostics, "cloud_round_trip": True}
    doc = json.loads(json.dumps(mobile_archive(res), allow_nan=False))
    if os.environ.get("SHUTTL_WRITE_FIXTURES") == "1":
        IOS_FIXTURE.parent.mkdir(parents=True, exist_ok=True)
        IOS_FIXTURE.write_text(json.dumps(doc, allow_nan=False, sort_keys=True, indent=1) + "\n", encoding="utf-8")
    committed = json.loads(IOS_FIXTURE.read_text(encoding="utf-8"))
    assert committed == doc, "iOS/Tests/Fixtures/cloud_archive.json is stale: rerun with SHUTTL_WRITE_FIXTURES=1"
    # What the iOS tests assert on, so a contract change cannot silently break them.
    assert doc['meta']['n_frames'] == 100 and len(doc['track']['xy']) == 100
    assert doc['camera']['image_size'][0] == 1920
    assert doc['players'][0]['track_id'] == 7 and doc['players'][0]['foot_world'][0] == -4
    assert len(doc['rallies'][0]['shots'][0]['segment']['frames']) == 31
