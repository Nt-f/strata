#!/usr/bin/env python3
"""Physical sanity checks of axis conventions that the synthetic round-trips cannot catch."""
import sys
from pathlib import Path
import numpy as np
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import ingest  # noqa: E402

# Phone upright in portrait: gravity points to the device bottom (CoreMotion g = (0, -1, 0)).
# The back camera's native image is landscape with +x (columns) running toward the Home button,
# i.e. toward the ground: gravity must be +x in the OpenCV camera frame.
assert np.allclose(ingest.device_to_cv([0, -1, 0]), [1, 0, 0]), ingest.device_to_cv([0, -1, 0])
# Phone flat on a table, screen up: gravity goes into the screen (g = (0, 0, -1)); the back camera
# looks at the table, so gravity is straight ahead: +z in OpenCV.
assert np.allclose(ingest.device_to_cv([0, 0, -1]), [0, 0, 1])
# The sensor's native orientation is landscape with the Home button / device bottom on the RIGHT
# (UIInterfaceOrientation.landscapeRight): the device's right edge (+x) is up, so g = (-1, 0, 0),
# and the native image is upright: gravity runs down the rows, +y in OpenCV.
assert np.allclose(ingest.device_to_cv([-1, 0, 0]), [0, 1, 0])
# The mapping must be a proper rotation.
M = np.array([ingest.device_to_cv(e) for e in np.eye(3)]).T
assert np.isclose(np.linalg.det(M), 1)
# ARKit camera -> OpenCV camera flip is the documented diag(1,-1,-1)
assert np.allclose(ingest.FLIP, np.diag([1, -1, -1, 1]))
print("conventions: OK")
