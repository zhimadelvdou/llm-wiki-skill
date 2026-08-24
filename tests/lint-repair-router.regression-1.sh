#!/bin/bash

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
ROUTER="$REPO_ROOT/scripts/lint-repair-router.js"

fail() {
  echo "FAIL: $1" >&2
  exit 1
}

assert_json() {
  local payload="$1"
  local assertion="$2"

  node - "$payload" "$assertion" <<'NODE'
"use strict";

const payload = JSON.parse(process.argv[2]);
const assertion = process.argv[3];

if (assertion === "index-plan") {
  if (payload.route !== "index-repair") process.exit(1);
  if (!payload.automatic_action || payload.automatic_action.requires_confirmation !== true) process.exit(1);
  if (typeof payload.automatic_action.plan_id !== "string" || !payload.automatic_action.plan_id.startsWith("sha256:")) process.exit(1);
  if (JSON.stringify(payload.automatic_action.index_unlisted_paths) !== JSON.stringify(["wiki/entities/Lonely.md"])) process.exit(1);
  const applyCommand = payload.automatic_action.apply_command;
  const planIdIndex = Array.isArray(applyCommand) ? applyCommand.indexOf("--plan-id") : -1;
  if (planIdIndex < 0 || applyCommand[planIdIndex + 1] !== payload.automatic_action.plan_id) process.exit(1);
  process.exit(0);
}

if (assertion === "index-apply") {
  if (payload.action !== "index-repair-applied") process.exit(1);
  if (payload.verified_index_unlisted_count !== 0) process.exit(1);
  process.exit(0);
}

if (assertion === "canonical-no-auto") {
  if (payload.route === "index-repair") process.exit(1);
  if (payload.automatic_action !== null) process.exit(1);
  process.exit(0);
}

if (assertion === "manual-plan") {
  if (payload.route !== "manual-review") process.exit(1);
  if (payload.automatic_action !== null) process.exit(1);
  if (!payload.manual_findings.some((item) => item.code === "broken_wikilink")) process.exit(1);
  process.exit(0);
}

if (assertion === "manual-apply") {
  if (payload.action !== "no-action" || payload.route !== "manual-review") process.exit(1);
  process.exit(0);
}

if (assertion === "preview-mismatch") {
  if (payload.route !== "manual-review") process.exit(1);
  if (payload.automatic_action !== null) process.exit(1);
  if (!payload.manual_findings.some((item) => item.code === "lint_fix_preview_mismatch")) process.exit(1);
  process.exit(0);
}

if (assertion === "preview-failure") {
  if (payload.route !== "manual-review") process.exit(1);
  if (payload.automatic_action !== null) process.exit(1);
  const finding = payload.manual_findings.find((item) => item.code === "lint_fix_preview_failed");
  if (!finding || !String(finding.detail || "").includes("forced preview failure")) process.exit(1);
  process.exit(0);
}

process.exit(1);
NODE
}

plan_id() {
  node - "$1" <<'NODE'
"use strict";

const payload = JSON.parse(process.argv[2]);
process.stdout.write(payload.automatic_action.plan_id);
NODE
}

tmp_dir="$(mktemp -d -t lint-repair-router.XXXXXX)"
trap 'rm -rf "$tmp_dir"' EXIT

index_root="$tmp_dir/index-repair"
mkdir -p "$index_root/wiki/entities"
printf '# Index\n\n## 实体页\n' > "$index_root/index.md"
printf '# Lonely\n' > "$index_root/wiki/entities/Lonely.md"

plan="$(node "$ROUTER" plan "$index_root" --json)" || fail "router should create an index repair plan"
assert_json "$plan" "index-plan" || fail "router should require confirmation for an unlisted index page"
index_plan_id="$(plan_id "$plan")"
if grep -F "Lonely" "$index_root/index.md" > /dev/null; then
  fail "planning must not modify index.md"
fi

if node "$ROUTER" apply-index "$index_root" --json > /dev/null 2>&1; then
  fail "apply-index must reject missing --confirm"
fi

applied="$(node "$ROUTER" apply-index "$index_root" --plan-id "$index_plan_id" --confirm --json)" || fail "router should apply index repair after confirmation"
assert_json "$applied" "index-apply" || fail "router should verify index repair"
grep -F -- "- [[Lonely]]" "$index_root/index.md" > /dev/null \
  || fail "index repair should add the unlisted page"

canonical_root="$tmp_dir/canonical-index"
mkdir -p "$canonical_root/wiki/entities"
printf '# Index\n\n## 实体页\n- [[wiki/entities/Codex]]\n' > "$canonical_root/index.md"
printf '# Codex\n' > "$canonical_root/wiki/entities/Codex.md"

canonical_plan="$(node "$ROUTER" plan "$canonical_root" --json)" \
  || fail "router should inspect canonical index links"
assert_json "$canonical_plan" "canonical-no-auto" \
  || fail "canonical index links must not enter the repair route"

manual_root="$tmp_dir/manual-review"
mkdir -p "$manual_root/wiki/entities"
printf '# Index\n\n## 实体页\n- [[Alpha]]\n' > "$manual_root/index.md"
printf '# Alpha\n\n[[Missing]]\n' > "$manual_root/wiki/entities/Alpha.md"
cp "$manual_root/index.md" "$tmp_dir/manual-before.md"

manual_plan="$(node "$ROUTER" plan "$manual_root" --json)" \
  || fail "router should plan manual review for a broken link"
assert_json "$manual_plan" "manual-plan" \
  || fail "broken links must remain manual review"

manual_apply="$(node "$ROUTER" apply-index "$manual_root" --confirm --json)" \
  || fail "router should safely no-op for manual findings"
assert_json "$manual_apply" "manual-apply" \
  || fail "manual review route must not write"
cmp "$tmp_dir/manual-before.md" "$manual_root/index.md" \
  || fail "manual review apply must not modify index.md"

stale_root="$tmp_dir/stale-plan"
mkdir -p "$stale_root/wiki/entities"
printf '# Index\n\n## 实体页\n' > "$stale_root/index.md"
printf '# First\n' > "$stale_root/wiki/entities/First.md"
stale_plan="$(node "$ROUTER" plan "$stale_root" --json)" \
  || fail "router should create a plan before testing staleness"
stale_plan_id="$(plan_id "$stale_plan")"
printf '# Second\n' > "$stale_root/wiki/entities/Second.md"
if node "$ROUTER" apply-index "$stale_root" --plan-id "$stale_plan_id" --confirm --json > /dev/null 2>&1; then
  fail "router must reject an apply command after the preview becomes stale"
fi
if grep -F "First" "$stale_root/index.md" > /dev/null; then
  fail "stale apply must not modify index.md"
fi

mismatch_repo="$tmp_dir/mismatch-repo"
mkdir -p "$mismatch_repo"
cp -R "$REPO_ROOT/scripts" "$mismatch_repo/scripts"
mkdir -p "$mismatch_repo/packages/workbench-contracts"
cp -R "$REPO_ROOT/packages/workbench-contracts/src" "$mismatch_repo/packages/workbench-contracts/src"
cp -R "$REPO_ROOT/deps" "$mismatch_repo/deps"
printf '#!/bin/bash\nprintf "=== lint-fix: low-risk auto-repair ===\\n"\nprintf "=== lint-fix complete: 0 fix(es) applied ===\\n"\n' \
  > "$mismatch_repo/scripts/lint-fix.sh"
chmod +x "$mismatch_repo/scripts/lint-fix.sh"

mismatch_root="$tmp_dir/preview-mismatch"
mkdir -p "$mismatch_root/wiki/entities"
printf '# Index\n\n## 实体页\n' > "$mismatch_root/index.md"
printf '# Unlisted\n' > "$mismatch_root/wiki/entities/Unlisted.md"
mismatch_plan="$(node "$mismatch_repo/scripts/lint-repair-router.js" plan "$mismatch_root" --json)" \
  || fail "router should return a manual plan when preview drifts"
assert_json "$mismatch_plan" "preview-mismatch" \
  || fail "preview mismatch must disable automatic repair"
if grep -F "Unlisted" "$mismatch_root/index.md" > /dev/null; then
  fail "preview mismatch must not modify index.md"
fi

failure_repo="$tmp_dir/preview-failure-repo"
mkdir -p "$failure_repo"
cp -R "$REPO_ROOT/scripts" "$failure_repo/scripts"
mkdir -p "$failure_repo/packages/workbench-contracts"
cp -R "$REPO_ROOT/packages/workbench-contracts/src" "$failure_repo/packages/workbench-contracts/src"
cp -R "$REPO_ROOT/deps" "$failure_repo/deps"
printf '#!/bin/bash\nprintf "forced preview failure\\n" >&2\nexit 7\n' \
  > "$failure_repo/scripts/lint-fix.sh"
chmod +x "$failure_repo/scripts/lint-fix.sh"

failure_root="$tmp_dir/preview-failure"
mkdir -p "$failure_root/wiki/entities"
printf '# Index\n\n## 实体页\n' > "$failure_root/index.md"
printf '# Unlisted\n' > "$failure_root/wiki/entities/Unlisted.md"
failure_plan="$(node "$failure_repo/scripts/lint-repair-router.js" plan "$failure_root" --json)" \
  || fail "router should return a manual plan when preview command fails"
assert_json "$failure_plan" "preview-failure" \
  || fail "preview command failure must disable automatic repair"
if grep -F "Unlisted" "$failure_root/index.md" > /dev/null; then
  fail "preview command failure must not modify index.md"
fi

echo "PASS: lint repair router regression"
