"""Load the explicitly named 1Password item into the child process, then join and leave.

Requires ZOOM_1PASSWORD_ITEM and either ZOOM_INVITATION_URL or ZOOM_MEETING_NUMBER.
Secrets and meeting URLs are never printed or written to files.
"""

import json
import os
from pathlib import Path
import subprocess
import sys
from urllib.parse import parse_qs, urlsplit


def main():
    env = dict(os.environ)
    invitation = env.get("ZOOM_INVITATION_URL")
    if invitation:
        parsed = urlsplit(invitation)
        host = (parsed.hostname or "").lower()
        parts = parsed.path.split("/")
        if (parsed.scheme != "https" or not (host == "zoom.us" or host.endswith(".zoom.us"))
                or parsed.username or parsed.password or len(parts) != 3
                or parts[1] != "j" or not parts[2].isascii() or not parts[2].isdigit()):
            raise ValueError("Expected a Zoom HTTPS /j/<meeting-number> invitation")
        env["ZOOM_MEETING_NUMBER"] = parts[2]
        env["ZOOM_MEETING_PASSWORD"] = parse_qs(parsed.query).get("pwd", [""])[0]
    if not env.get("ZOOM_MEETING_NUMBER"):
        raise ValueError("Set ZOOM_INVITATION_URL or ZOOM_MEETING_NUMBER")
    if not (env.get("ZOOM_CLIENT_ID") and env.get("ZOOM_CLIENT_SECRET")):
        item = env.get("ZOOM_1PASSWORD_ITEM")
        if not item:
            raise ValueError("Set ZOOM_1PASSWORD_ITEM or supply credentials through environment variables")
        result = subprocess.run(
            ["op", "item", "get", item, "--format", "json"],
            check=True, capture_output=True, text=True, timeout=30,
        )
        fields = {field.get("label"): field.get("value", "")
                  for field in json.loads(result.stdout)["fields"]}
        env["ZOOM_CLIENT_ID"] = fields["Client ID"]
        env["ZOOM_CLIENT_SECRET"] = fields["Client Secret"]
    env.pop("ZOOM_INVITATION_URL", None)
    root = Path(__file__).resolve().parent.parent
    if env.get("ZOOM_MEDIA_ROUNDTRIP") == "1":
        command = ["swift", "run", "ZoomMediaProbe"]
    else:
        env["ZOOM_LIVE_TEST"] = "1"
        command = ["swift", "test", "--filter", "liveMeetingJoinAndLeave"]
    return subprocess.run(command, cwd=root, env=env).returncode


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, KeyError, FileNotFoundError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as error:
        # Never dump op output, credential values, or the environment on failure.
        print(f"Probe setup failed ({type(error).__name__}). Check input and 1Password sign-in.", file=sys.stderr)
        sys.exit(2)
