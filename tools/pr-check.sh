#!/bin/sh
# Run the local checks for the areas changed since origin/main. --dry-run only prints them.
# The patterns mirror the changes jobs in .github/workflows; edit both together.
set -eu
cd "$(dirname "$0")/.."
dry=false
case "${1:-}" in
  --dry-run) dry=true ;;
  "") ;;
  *) echo "usage: sh tools/pr-check.sh [--dry-run]" >&2; exit 2 ;;
esac

base=$(git merge-base origin/main HEAD)
files=$(git diff --name-only --no-renames "$base"; git ls-files --others --exclude-standard)

changed() { printf '%s\n' "$files" | grep -qE "$1"; }
run() {
  echo "+ $1"
  if [ "$dry" = false ]; then (eval "$1"); fi
}

if changed '^(backend/|contracts/|fixtures/|tests/api/|tests/contracts/|tools/(bruno/|phase2-live)|package\.json|pnpm-lock|pnpm-workspace|\.github/workflows/backend\.yml$)'; then
  run 'cd backend && ./dev check contractTest'
fi
if changed '^(contracts/|fixtures/|design/|tests/contracts/|tools/(daily|expansion)-review|package\.json|pnpm-lock|pnpm-workspace)'; then
  run 'pnpm test:contracts'
fi
if changed '^(web/|contracts/|fixtures/|design/|tests/contracts/|tests/e2e/|tools/(daily|expansion)-review|package\.json|pnpm-lock|pnpm-workspace|\.github/workflows/web\.yml$)'; then
  run 'cd web && pnpm lint && pnpm typecheck'
fi
if changed '^(ios/|contracts/|fixtures/|\.swiftlint|\.github/workflows/ios\.yml$)'; then
  echo 'iOS changed. Simulators are not started automatically; run:'
  echo "  xcodebuild test -project ios/Plug.xcodeproj -scheme Plug -only-testing:PlugTests -destination 'platform=iOS Simulator,id=<UUID>' CODE_SIGN_IDENTITY=\"-\" CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=\"\" PROVISIONING_PROFILE_SPECIFIER=\"\""
fi
