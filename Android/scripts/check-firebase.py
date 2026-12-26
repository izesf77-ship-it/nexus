"""Validate the Android client file or a VPS service account without printing credentials."""
import argparse
import json
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("kind", choices=("client", "server"))
parser.add_argument("file", type=Path)
parser.add_argument("--project", default="nexus-ecdba")
args = parser.parse_args()
try:
    data = json.loads(args.file.read_text(encoding="utf-8-sig"))
    if args.kind == "client":
        info = data["project_info"]
        sender = info["project_number"]
        matches = [c for c in data["client"] if c["client_info"]["android_client_info"]["package_name"]
                   == "com.nexus.messenger.android"]
        valid = (info["project_id"] == args.project and sender.isdigit()
                 and len(matches) == 1 and "private_key" not in data
                 and matches[0]["client_info"]["mobilesdk_app_id"].startswith(f"1:{sender}:android:")
                 and bool(matches[0]["api_key"][0]["current_key"].strip()))
    else:
        valid = (data["type"] == "service_account" and data["project_id"] == args.project
                 and data["client_email"] == f"nexus-push@{args.project}.iam.gserviceaccount.com"
                 and data["private_key"].startswith("-----BEGIN PRIVATE KEY-----")
                 and bool(data["private_key_id"]))
except (ValueError, KeyError, TypeError, IndexError, AttributeError, OSError):
    valid = False
if not valid:
    raise SystemExit(f"Invalid Firebase {args.kind} configuration. Check file type and project.")
print(f"Firebase {args.kind} configuration matches the expected project.")
