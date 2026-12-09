#!/usr/bin/env python3
"""Generate gitignored iOS build-time secret configs from secrets/:
  - secrets/build.properties -> ios/Sources/SliceKit/Resources/config/build-secrets.json
  - secrets/GoogleService-Info.plist -> ios/GoogleService-Info.plist and
    ios/Sources/SliceKit/Resources/config/GoogleService-Info.plist (when present)
"""

from pathlib import Path
import json
import os
import shutil
import sys

ROOT = Path(__file__).resolve().parents[2]
PROPS_PATH = ROOT / "secrets" / "build.properties"
OUT_PATH = ROOT / "ios" / "Sources" / "SliceKit" / "Resources" / "config" / "build-secrets.json"
FIREBASE_SRC = ROOT / "secrets" / "GoogleService-Info.plist"
FIREBASE_OUT_XCODE = ROOT / "ios" / "GoogleService-Info.plist"
FIREBASE_OUT_SPM = ROOT / "ios" / "Sources" / "SliceKit" / "Resources" / "config" / "GoogleService-Info.plist"

ALLOWED_KEYS = {
    "CLOUD_GATEWAY_GLOBAL",
    "CLOUD_GATEWAY_CHINA",
    "CLOUD_LOGIN_URL_GLOBAL",
    "CLOUD_LOGIN_URL_CHINA",
    "CLOUD_COOKIE_DOMAINS",
    "CLOUD_CLIENT_ID",
    "CLOUD_LEGACY_CLIENT_ID",
    "CLOUD_OAUTH_CLIENT_ID",
    "CLOUD_RSA_PUBLIC_KEY",
    "AGORA_APP_ID",
    "BAMBU_LOGIN_AES_KEY",
    "BAMBU_LOGIN_AES_KEY_ALT",
    "BAMBU_LOGIN_AES_IV",
    "THINGIVERSE_TOKEN",
    "THINGIVERSE_TOKEN_IOS",
    "PRINTABLES_OAUTH_CLIENT_ID",
    "PRINTABLES_OAUTH_REDIRECT_URI",
}


def parse_properties(path: Path) -> dict[str, str]:
    values: dict[str, str] = {}
    if not path.is_file():
        return values
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if k in ALLOWED_KEYS:
            values[k] = v.replace("\\n", "\n")
    return values


def main() -> int:
    props = parse_properties(PROPS_PATH)
    OUT_PATH.parent.mkdir(parents=True, exist_ok=True)
    OUT_PATH.write_text(json.dumps(props, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    os.chmod(OUT_PATH, 0o600)
    print(f"wrote {OUT_PATH.relative_to(ROOT)} ({len(props)} keys)")

    if FIREBASE_SRC.is_file():
        for dst in (FIREBASE_OUT_XCODE, FIREBASE_OUT_SPM):
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(FIREBASE_SRC, dst)
            os.chmod(dst, 0o600)
            print(f"copied {dst.relative_to(ROOT)}")
    else:
        for dst in (FIREBASE_OUT_XCODE, FIREBASE_OUT_SPM):
            if dst.exists():
                dst.unlink()
        print("skipped GoogleService-Info.plist (not present in secrets/)")

    return 0


if __name__ == "__main__":
    sys.exit(main())
