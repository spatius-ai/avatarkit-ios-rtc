#!/usr/bin/env python3
"""Launch the installed RTC demo on an iPhone with an authenticated test room."""

import argparse
import getpass
import json
from pathlib import Path
import subprocess
import tempfile
import urllib.request
import uuid


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True, help="iPhone identifier from xcrun devicectl list devices")
    parser.add_argument("--bundle-id", default="ai.spatius.avatarkit.rtcdemo")
    parser.add_argument("--avatar-dir", required=True, type=Path,
                        help="Local Prism directory named for the avatar UUID. Contains metadata.json, "
                             "sd.ply or sd.ply.gz, shape.pb or baked_shape.pb, and idle.pb.")
    source = parser.add_mutually_exclusive_group(required=True)
    source.add_argument("--agent-server", help="HTTPS Agent Server origin. Prompts for a valid Feishu demo session.")
    source.add_argument("--room-file", type=Path,
                        help="Freshly issued viewer JSON with trtc, token, url, appId and avatarId")
    args = parser.parse_args()
    asset = args.avatar_dir.resolve(strict=True)
    avatar_id = str(uuid.UUID(asset.name))
    if asset.name != avatar_id or not all((asset / f).is_file() for f in ("metadata.json", "idle.pb")):
        parser.error("Supply the SDK-compatible asset directory named for the avatar UUID.")
    copy = ["xcrun", "devicectl", "device", "copy", "to", "--device", args.device,
            "--domain-type", "appDataContainer", "--domain-identifier", args.bundle_id]
    subprocess.run(copy + ["--source", str(asset), "--destination", "Documents/" + avatar_id], check=True)

    if args.room_file:
        room = json.loads(args.room_file.read_bytes())
    else:
        origin = args.agent_server.rstrip("/")
        if not origin.startswith("https://"):
            parser.error("--agent-server must use HTTPS")
        session = getpass.getpass("Feishu demo session token: ")
        def api(path, body=None):
            req = urllib.request.Request(origin + path,
                                         data=json.dumps(body).encode() if body else None,
                                         headers={"Authorization": "Bearer " + session, "Content-Type": "application/json"})
            with urllib.request.urlopen(req, timeout=75) as response:
                return json.load(response)
        app_id = api("/api/avatar-config?avatarVersion=v2&avatarEnvironment=test")["appId"]
        url = api("/api/livekit-url")["url"]
        room = api("/api/trtc-token", {"participantName": "ios-demo", "avatarVersion": "v2",
                                       "avatarEnvironment": "test", "avatarId": avatar_id, "canPublish": True})
        room.update(appId=app_id, url=url, avatarId=avatar_id)
    if room.get("avatarId") != avatar_id:
        parser.error("The issued room and the local assets must use the same avatar ID.")
    # Write only the viewer fields the app consumes. Server credentials stay off-device.
    viewer = {key: room["trtc"][key] for key in ("sdkAppId", "strRoomId", "userId", "userSig", "publisherId")}
    ticket = {key: room[key] for key in ("appId", "avatarId", "url", "token")}
    with tempfile.NamedTemporaryFile(mode="w") as tmp:
        json.dump(dict(ticket, trtc=viewer), tmp)
        tmp.flush()
        subprocess.run(copy + ["--source", tmp.name, "--destination", "Documents/room.json"], check=True)
    subprocess.run(["xcrun", "devicectl", "device", "process", "launch", "--device", args.device,
                    "--terminate-existing", args.bundle_id, "--", "--trtc-test"], check=True)


if __name__ == "__main__":
    main()
