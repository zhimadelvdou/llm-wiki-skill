#!/bin/bash
# Regression: lint-fix must not duplicate existing canonical index links.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP_DIR="$(mktemp -d -t lint-fix-canonical-index.XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

WIKI_ROOT="$TMP_DIR/wiki-root"
mkdir -p "$WIKI_ROOT/wiki/entities" "$WIKI_ROOT/wiki/topics"

cat > "$WIKI_ROOT/index.md" <<'EOF'
# Index

## 实体页
- [[wiki/entities/Codex.md|Codex]]

## 主题页
- [[wiki/topics/Testing.md#Details|Testing]]
EOF

printf '# Codex\n' > "$WIKI_ROOT/wiki/entities/Codex.md"
printf '# Testing\n' > "$WIKI_ROOT/wiki/topics/Testing.md"

output="$(bash "$REPO_ROOT/scripts/lint-fix.sh" "$WIKI_ROOT" --dry-run)" \
  || fail "lint-fix.sh should run successfully"

if printf '%s\n' "$output" | grep -F -- 'Would add [[Codex]]' > /dev/null; then
  fail "canonical entity link was proposed again"
fi

if printf '%s\n' "$output" | grep -F -- 'Would add [[Testing]]' > /dev/null; then
  fail "canonical topic link was proposed again"
fi

printf '%s\n' "$output" | grep -F -- '(all pages already listed)' > /dev/null \
  || fail "canonical links should leave no unlisted pages"

AMBIGUOUS_ROOT="$TMP_DIR/ambiguous-wiki"
mkdir -p "$AMBIGUOUS_ROOT/wiki/entities" "$AMBIGUOUS_ROOT/wiki/topics"

cat > "$AMBIGUOUS_ROOT/index.md" <<'EOF'
# Index

## 实体页
- [[Codex]]

## 主题页
EOF

printf '# Codex entity\n' > "$AMBIGUOUS_ROOT/wiki/entities/Codex.md"
printf '# Codex topic\n' > "$AMBIGUOUS_ROOT/wiki/topics/Codex.md"

output="$(bash "$REPO_ROOT/scripts/lint-fix.sh" "$AMBIGUOUS_ROOT" --dry-run)" \
  || fail "lint-fix.sh should run successfully for ambiguous bare links"

printf '%s\n' "$output" | grep -F -- 'Would add [[wiki/entities/Codex.md]]' > /dev/null \
  || fail "ambiguous bare link should not hide the entity page"
printf '%s\n' "$output" | grep -F -- 'Would add [[wiki/topics/Codex.md]]' > /dev/null \
  || fail "ambiguous bare link should not hide the topic page"

bash "$REPO_ROOT/scripts/lint-fix.sh" "$AMBIGUOUS_ROOT" > /dev/null \
  || fail "lint-fix.sh should add unlisted pages with canonical links"
grep -Fx -- '- [[wiki/entities/Codex.md]]' "$AMBIGUOUS_ROOT/index.md" > /dev/null \
  || fail "entity page should be added with its canonical link"
grep -Fx -- '- [[wiki/topics/Codex.md]]' "$AMBIGUOUS_ROOT/index.md" > /dev/null \
  || fail "topic page should be added with its canonical link"

echo "PASS: lint-fix canonical index regression"
