#!/usr/bin/env python3
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///

"""Build and run the labeler in an explicitly selected OpenShell workspace."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent / "bin"))

from launch import main

if __name__ == "__main__":
    raise SystemExit(main())
