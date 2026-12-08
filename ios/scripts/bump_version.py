#!/usr/bin/env python3
"""Update CFBundleShortVersionString / CFBundleVersion in ios/Info.plist and ios/project.yml."""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
from pathlib import Path

IOS_DIR = Path(__file__).resolve().parents[1]
INFO_PLIST = IOS_DIR / "Info.plist"
PROJECT_YML = IOS_DIR / "project.yml"


def main() -> int:
    parser = argparse.ArgumentParser(description="Bump iOS marketing version and build number.")
    parser.add_argument("--version", help="CFBundleShortVersionString / MARKETING_VERSION (e.g. 1.0.0)")
    parser.add_argument("--build", help="CFBundleVersion / CURRENT_PROJECT_VERSION (e.g. 2)")
    args = parser.parse_args()

    if not args.version and not args.build:
        parser.error("Provide at least one of --version or --build")

    with INFO_PLIST.open("rb") as f:
        plist = plistlib.load(f)
    if args.version:
        plist["CFBundleShortVersionString"] = args.version
    if args.build:
        plist["CFBundleVersion"] = str(args.build)
    with INFO_PLIST.open("wb") as f:
        plistlib.dump(plist, f, sort_keys=False)

    yml = PROJECT_YML.read_text(encoding="utf-8")
    if args.version:
        yml = re.sub(
            r'(MARKETING_VERSION:\s*)"[^"]*"',
            rf'\g<1>"{args.version}"',
            yml,
            count=1,
        )
    if args.build:
        yml = re.sub(
            r'(CURRENT_PROJECT_VERSION:\s*)"[^"]*"',
            rf'\g<1>"{args.build}"',
            yml,
            count=1,
        )
    PROJECT_YML.write_text(yml, encoding="utf-8")

    print(
        f"Updated iOS version -> marketing={plist['CFBundleShortVersionString']} "
        f"build={plist['CFBundleVersion']}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
