#!/usr/bin/env bash
set -euo pipefail

# Installs the repository pre-commit secret guard into the shared git hooks dir
# (works for both standard clones and linked git worktrees).
COMMON_DIR="$(git rev-parse --git-common-dir)"
HOOK_PATH="${COMMON_DIR}/hooks/pre-commit"
mkdir -p "$(dirname "$HOOK_PATH")"

cat > "$HOOK_PATH" <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
ROOT="$(git rev-parse --show-toplevel)"
if [ -f "${ROOT}/scripts/check_no_secrets.py" ]; then
    python3 "${ROOT}/scripts/check_no_secrets.py" --staged
fi
HOOK

chmod +x "$HOOK_PATH"
echo "Installed pre-commit secret guard at ${HOOK_PATH}"
