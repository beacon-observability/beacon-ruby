"""Run the Security wire probe against an explicitly configured compatible receiver."""

import os
from pathlib import Path
import subprocess

if not os.environ.get("BEACON_SECURITY_EXPORTER_ENDPOINT"):
    raise SystemExit("Set BEACON_SECURITY_EXPORTER_ENDPOINT and BEACON_VALIDATION_RUN")
subprocess.run(["ruby", str(Path(__file__).with_name("live_probe.rb"))], check=True)
