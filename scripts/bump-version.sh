#!/usr/bin/env bash
# scripts/bump-version.sh — Synchronize VERSION across Sources/PiplyCore/PiplyVersion.swift and Info.plist.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
VERSION_FILE="$PROJECT_DIR/VERSION"
CURRENT="$(tr -d '[:space:]' < "$VERSION_FILE")"
ARG="${1:-patch}"
DRY_RUN=0
if [[ "${2:-}" == "--dry-run" ]]; then DRY_RUN=1; fi

IFS='.' read -r MAJOR MINOR PATCH <<< "$CURRENT"
case "$ARG" in
    patch) NEXT="${MAJOR}.${MINOR}.$((PATCH + 1))" ;;
    minor) NEXT="${MAJOR}.$((MINOR + 1)).0" ;;
    major) NEXT="$((MAJOR + 1)).0.0" ;;
    [0-9]*.[0-9]*.[0-9]*) NEXT="$ARG" ;;
    *) echo "Usage: $0 [patch|minor|major|X.Y.Z] [--dry-run]" >&2; exit 2 ;;
esac

echo "Version: ${CURRENT} -> ${NEXT}"
if [[ "$DRY_RUN" -eq 1 ]]; then exit 0; fi

printf '%s\n' "$NEXT" > "$VERSION_FILE"
sed -i '' -E "s/public static let current = \"[^\"]+\"/public static let current = \"${NEXT}\"/" \
    "$PROJECT_DIR/Sources/PiplyCore/PiplyVersion.swift"
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString ${NEXT}" \
    "$PROJECT_DIR/Sources/PiplyApp/Resources/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion ${NEXT}" \
    "$PROJECT_DIR/Sources/PiplyApp/Resources/Info.plist"
echo "Updated VERSION, PiplyVersion.swift, and Info.plist to ${NEXT}"
