"""Run Swift tests against a disposable loopback server, then stop the server."""

import os
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parent.parent
server = subprocess.Popen(
    [sys.executable, str(root / "Scripts/loopback_server.py")],
    stdout=subprocess.PIPE,
    text=True,
)
try:
    port = server.stdout.readline().strip()
    if not port.isdecimal():
        raise RuntimeError("Loopback server did not report a port")
    result = subprocess.run(
        ["swift", "test"],
        cwd=root,
        env={**os.environ, "ZOOM_LOOPBACK_PORT": port},
    )
finally:
    server.terminate()
    server.wait(timeout=10)
sys.exit(result.returncode)
