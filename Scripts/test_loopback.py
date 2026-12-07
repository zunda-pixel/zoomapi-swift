"""Run Swift tests against a disposable loopback server, then stop the server."""

import os
import signal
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
    tests = subprocess.Popen(
        ["swift", "test"],
        cwd=root,
        env={**os.environ, "ZOOM_LOOPBACK_PORT": port},
        start_new_session=True,
    )
    try:
        returncode = tests.wait(timeout=600)
    except subprocess.TimeoutExpired:
        os.killpg(tests.pid, signal.SIGKILL)
        tests.wait()
        raise
finally:
    server.terminate()
    server.wait(timeout=10)
sys.exit(returncode)
