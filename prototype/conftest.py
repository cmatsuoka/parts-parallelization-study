"""Test setup: make craft-parts and this package importable."""

import os
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
CRAFT_PARTS = os.environ.get(
    "CRAFT_PARTS", str(HERE.parents[2] / "craft-parts")
)

for path in (str(HERE), CRAFT_PARTS):
    if path not in sys.path:
        sys.path.insert(0, path)
