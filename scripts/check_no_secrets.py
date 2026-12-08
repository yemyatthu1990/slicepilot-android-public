#!/usr/bin/env python3
"""
Pre-commit and repository secret guard for SlicePilot.

Checks staged changes (--staged, default) or all tracked files (--all) for:
  1. Forbidden paths (secrets/, knowledge/, AGENTS.md, google-services.json, keystores).
  2. Non-URL secret values loaded dynamically from local secrets/build.properties.
  3. Private key headers.
"""

from __future__ import annotations

import argparse
import re
import subprocess
import sys
from pathlib import Path

FORBIDDEN_EXACT = {
    "AGENTS.md",
    "android/app/google-services.json",
    "android/local.properties",
    "ios/GoogleService-Info.plist",
    "ios/Sources/SlicePilot/Resources/GoogleService-Info.plist",
    "ios/Sources/SliceKit/Resources/config/build-secrets.json",
}

FORBIDDEN_PREFIXES = (
    "secrets/",
    "knowledge/",
)

FORBIDDEN_SUFFIXES = (
    ".jks",
    ".keystore",
    ".p12",
    ".pfx",
    ".p8",
    ".mobileprovision",
    ".cer",
)

PRIVATE_KEY_RE = re.compile(r"-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----")


def repo_root() -> Path:
    out = subprocess.check_output(
        ["git", "rev-parse", "--show-toplevel"], text=True
    ).strip()
    return Path(out)


PUBLIC_CLIENT_ID_VALUES = {
    "account",
    "slicer",
    "nexprint",
    "satellite",
}


def load_local_secrets(root: Path) -> list[tuple[str, str]]:
    """Loads non-URL secret values from secrets/build.properties if present locally."""
    props_path = root / "secrets" / "build.properties"
    if not props_path.is_file():
        return []
    found: list[tuple[str, str]] = []
    for raw in props_path.read_text(encoding="utf-8", errors="ignore").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if not value or len(value) < 4:
            continue
        if value.startswith("http://") or value.startswith("https://"):
            continue
        if key in {"CLOUD_CLIENT_ID", "CLOUD_OAUTH_CLIENT_ID"} and value.lower() in PUBLIC_CLIENT_ID_VALUES:
            continue
        if "BEGIN PUBLIC KEY" in value:
            # Check inner base64 chunks so single-line or multi-line PEM blocks are caught.
            body_lines = [
                ln.strip()
                for ln in value.replace("\\n", "\n").splitlines()
                if ln.strip() and "PUBLIC KEY" not in ln
            ]
            for ln in body_lines:
                if len(ln) >= 24:
                    found.append((key, ln))
                    break
        else:
            found.append((key, value))
    return found


def is_forbidden_path(path: str) -> bool:
    if path in FORBIDDEN_EXACT:
        return True
    if any(path.startswith(p) for p in FORBIDDEN_PREFIXES):
        return True
    if path.startswith("secrets.example/"):
        return False
    if any(path.endswith(s) for s in FORBIDDEN_SUFFIXES):
        return True
    return False


def check_content(
    path: str,
    text: str,
    secrets: list[tuple[str, str]],
    violations: list[str],
) -> None:
    if PRIVATE_KEY_RE.search(text):
        violations.append(f"{path}: contains private key block")
    for key_name, secret_val in secrets:
        if len(secret_val) <= 6:
            # Short identifiers (e.g. client IDs): match as quoted literal or query value.
            patterns = (
                f'"{secret_val}"',
                f"'{secret_val}'",
                f"={secret_val}",
            )
            if any(p in text for p in patterns):
                violations.append(f"{path}: contains secret value for {key_name}")
        elif secret_val in text:
            violations.append(f"{path}: contains secret value for {key_name}")


def run_staged(root: Path, secrets: list[tuple[str, str]]) -> list[str]:
    violations: list[str] = []
    files = subprocess.check_output(
        ["git", "diff", "--cached", "--name-only", "--diff-filter=ACMR"],
        cwd=root,
        text=True,
    ).splitlines()
    for rel in files:
        if not rel:
            continue
        if is_forbidden_path(rel):
            violations.append(f"{rel}: forbidden path must not be committed")
            continue
        try:
            blob = subprocess.check_output(["git", "show", f":{rel}"], cwd=root)
        except subprocess.CalledProcessError:
            continue
        if b"\x00" in blob[:4096]:
            continue
        check_content(rel, blob.decode("utf-8", errors="ignore"), secrets, violations)
    return violations


def run_all(root: Path, secrets: list[tuple[str, str]]) -> list[str]:
    violations: list[str] = []
    files = subprocess.check_output(
        ["git", "ls-files"], cwd=root, text=True
    ).splitlines()
    for rel in files:
        if not rel:
            continue
        if is_forbidden_path(rel):
            violations.append(f"{rel}: forbidden path is tracked")
            continue
        full = root / rel
        if not full.is_file():
            continue
        raw = full.read_bytes()
        if b"\x00" in raw[:4096]:
            continue
        check_content(rel, raw.decode("utf-8", errors="ignore"), secrets, violations)
    return violations


def main() -> int:
    parser = argparse.ArgumentParser(description="Check for leaked secrets before commit.")
    group = parser.add_mutually_exclusive_group()
    group.add_argument("--staged", action="store_true", help="Check staged changes (default)")
    group.add_argument("--all", action="store_true", help="Check all tracked files")
    args = parser.parse_args()

    root = repo_root()
    secrets = load_local_secrets(root)
    violations = run_all(root, secrets) if args.all else run_staged(root, secrets)
    if violations:
        print("ERROR: secret/private-file check failed:", file=sys.stderr)
        for v in violations:
            print(f"  - {v}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
