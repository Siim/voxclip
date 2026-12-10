#!/usr/bin/env python3
"""Write synthetic camera color render vectors shared by Mac and Windows."""

import json
from pathlib import Path


fixture = Path(__file__).resolve().parents[3] / "shared/fixtures/clip-render/camera-lut-renders.json"
fixture.write_text(json.dumps({
    "extendedLook": {
        "cube": "LUT_1D_SIZE 2\n-1 -0.5 0\n1 1.5 1.5\n",
        "input": [128, 128, 64],
        "amount": 50,
        "expected": [65, 128, 80],
    },
    "stacked": {
        "conversion": "LUT_1D_SIZE 2\n0.2 0.4 0.6\n0.2 0.4 0.6\n",
        "cube": "LUT_1D_SIZE 2\n1 0 0\n0 1 0.5\n",
        "amount": 50,
        "expected": [128, 102, 115],
    },
}, indent=2) + "\n")
