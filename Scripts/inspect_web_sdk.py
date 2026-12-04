"""Verify the inspected Web SDK file and report protocol locations without copying code."""

import hashlib
import json
from pathlib import Path
import sys

source = Path(sys.argv[1]).read_bytes()
expected = "5a9a9ecb0f2c954e6b88c86f3fe44c708f1c73d7185c732185c200dee249b845"
digest = hashlib.sha256(source).hexdigest()
if digest != expected:
    raise SystemExit("Input differs from inspected Web Meeting SDK 6.10.5")

patterns = {
    "meeting_info_endpoint": b"/api/v1/wc/info",
    "meeting_info_transport": b"function xj(e,t)",
    "form_content_type": b'headers:{"Content-Type":"application/x-www-form-urlencoded"},withCredentials:!0',
    "rwg_sequence_increment": b"this.seq+=1;const t=this.seq",
    "rwg_heartbeat": b"this.sendMessageToRwg({evt:0})",
    "rwg_join": b"joinMeeting(e){return{seq:this.sendMessageToRwg({evt:4097",
    "rwg_leave": b"leaveMeeting(e=!1){const t=e?4364:4103",
}
locations = {}
for name, pattern in patterns.items():
    offset = source.find(pattern)
    if offset < 0:
        raise SystemExit(f"Missing source anchor: {name}")
    locations[name] = {"byte_offset": offset}

print(json.dumps({
    "package": "@zoom/meetingsdk",
    "version": "6.10.5",
    "file": "dist/zoom-meeting-6.10.5.min.js",
    "sha256": digest,
    "observations": locations,
    "verification": "static source inspection; not native iOS or live meeting verification",
}, indent=2))
