#!/usr/bin/env node
"use strict";

const path = require("node:path");
const { createHash } = require("node:crypto");
const { spawnSync } = require("node:child_process");

const SCRIPT_DIR = __dirname;
const LINT_RUNNER = path.join(SCRIPT_DIR, "lint-runner.sh");
const LINT_FIX = path.join(SCRIPT_DIR, "lint-fix.sh");

function usage() {
  return [
    "Usage:",
    "  node scripts/lint-repair-router.js plan <kb-root> [--json]",
    "  node scripts/lint-repair-router.js apply-index <kb-root> --plan-id <id> --confirm [--json]"
  ].join("\n");
}

function parseArgs(argv) {
  const args = argv.slice(2);
  const command = args.shift();
  const wikiRoot = args.shift();

  if (!["plan", "apply-index"].includes(command) || !wikiRoot) {
    throw new Error(usage());
  }

  let json = false;
  let confirm = false;
  let planId = null;
  const seen = new Set();
  for (let index = 0; index < args.length; index += 1) {
    const flag = args[index];
    if (flag === "--plan-id") {
      if (seen.has(flag)) {
        throw new Error("Duplicate argument: " + flag);
      }
      const value = args[index + 1];
      if (!value || value.startsWith("--")) {
        throw new Error("--plan-id requires a value");
      }
      seen.add(flag);
      planId = value;
      index += 1;
      continue;
    }
    if (!["--json", "--confirm"].includes(flag)) {
      throw new Error("Unknown argument: " + flag + "\n" + usage());
    }
    if (seen.has(flag)) {
      throw new Error("Duplicate argument: " + flag);
    }
    seen.add(flag);
    if (flag === "--json") json = true;
    if (flag === "--confirm") confirm = true;
  }

  if (command === "plan" && (confirm || planId)) {
    throw new Error("plan only accepts --json");
  }
  if (command === "apply-index" && !confirm) {
    throw new Error("apply-index requires explicit --confirm");
  }

  return { command, wikiRoot: path.resolve(wikiRoot), json, planId };
}

function runCommand(command, args) {
  const result = spawnSync(command, args, { encoding: "utf8" });
  if (result.error) {
    throw new Error("Failed to run " + command + ": " + result.error.message);
  }
  if (result.status !== 0) {
    const detail = [result.stdout, result.stderr].filter(Boolean).join("\n").trim();
    throw new Error(command + " exited with " + result.status + (detail ? ":\n" + detail : ""));
  }
  return result.stdout || "";
}

function readLintReport(wikiRoot) {
  const output = runCommand("bash", [LINT_RUNNER, wikiRoot, "--json"]);
  try {
    return JSON.parse(output);
  } catch (error) {
    throw new Error("lint-runner.sh returned invalid JSON: " + error.message);
  }
}

function addFinding(findings, code, count, detail) {
  if (!Number.isFinite(count) || count <= 0) return;
  const finding = { code, count };
  if (detail) finding.detail = detail;
  findings.push(finding);
}

function collectManualFindings(report) {
  const derived = report.derived || {};
  const findings = [];

  addFinding(findings, "orphan_page", Number(derived.orphan_count || 0));
  addFinding(findings, "index_target_missing", Number(derived.index_missing_count || 0));
  addFinding(findings, "broken_wikilink", Number(derived.broken_count || 0));
  addFinding(findings, "image_path_missing", Number(derived.image_issue_count || 0));

  const sourceSignal = derived.source_signal || {};
  addFinding(findings, "source_signal_missing", Number(sourceSignal.missing_sources || 0));
  addFinding(findings, "source_signal_empty", Number(sourceSignal.empty_sources || 0));
  addFinding(findings, "source_signal_invalid", Number(sourceSignal.invalid_sources || 0));

  const groupCounts = new Map();
  const groups = report.warning_report && Array.isArray(report.warning_report.groups)
    ? report.warning_report.groups
    : [];
  for (const group of groups) {
    const code = group.code || "unknown_lint_warning";
    const count = Number(group.occurrence_count || 0);
    if (count <= 0) continue;
    groupCounts.set(code, (groupCounts.get(code) || 0) + count);
  }
  for (const [code, count] of groupCounts) {
    if (!findings.some((finding) => finding.code === code)) {
      addFinding(findings, code, count);
    }
  }

  const stalePending = Array.isArray(report.stale_pending_wrappers)
    ? report.stale_pending_wrappers.length
    : 0;
  addFinding(findings, "stale_pending_wrapper", stalePending);

  return findings.sort((left, right) => left.code.localeCompare(right.code, "en"));
}

function resolvePreviewTarget(target, expectedPaths) {
  const normalized = target.split("|", 1)[0].split("#", 1)[0].replace(/\.md$/, "");
  const canonicalMatches = expectedPaths.filter((expectedPath) => {
    const withoutExtension = expectedPath.replace(/\.md$/, "");
    return normalized === withoutExtension;
  });
  if (canonicalMatches.length === 1) return canonicalMatches[0];

  const bareMatches = expectedPaths.filter((expectedPath) => (
    path.posix.basename(expectedPath, ".md") === normalized
  ));
  return bareMatches.length === 1 ? bareMatches[0] : null;
}

function inspectPreview(wikiRoot, expectedPaths) {
  let output;
  try {
    output = runCommand("bash", [LINT_FIX, wikiRoot, "--dry-run"]).trim();
  } catch (error) {
    return {
      output: "",
      proposed_targets: [],
      resolved_targets: [],
      matches_expected: false,
      preview_failed: true,
      failure_reason: "lint-fix dry-run failed: " + error.message,
      mismatch_reason: null
    };
  }
  const proposedTargets = [];
  const pattern = /^\s*\[dry-run\] Would add \[\[([^\]]+)\]\] under /gm;
  let match;
  while ((match = pattern.exec(output)) !== null) {
    proposedTargets.push(match[1]);
  }

  const resolvedTargets = proposedTargets.map((target) => (
    resolvePreviewTarget(target, expectedPaths)
  ));
  const expected = [...expectedPaths].sort();
  const actual = [...resolvedTargets].sort();
  const distinctActual = new Set(actual);
  const matchesExpected = (
    actual.length === expected.length
    && distinctActual.size === actual.length
    && actual.every((target, index) => target === expected[index])
  );

  return {
    output,
    proposed_targets: proposedTargets,
    resolved_targets: resolvedTargets,
    matches_expected: matchesExpected,
    preview_failed: false,
    failure_reason: null,
    mismatch_reason: matchesExpected
      ? null
      : "lint-fix dry-run proposals do not exactly match lint-runner index_unlisted_paths"
  };
}

function createPlanId(wikiRoot, report, expectedPaths, preview) {
  const payload = JSON.stringify({
    wiki_root: wikiRoot,
    lint_report: report,
    index_unlisted_paths: expectedPaths,
    proposed_targets: preview.proposed_targets,
    preview_output: preview.output
  });
  return "sha256:" + createHash("sha256").update(payload).digest("hex");
}

function buildPlan(wikiRoot, report) {
  const derived = report.derived || {};
  const unlistedPaths = Array.isArray(derived.index_unlisted_paths)
    ? [...derived.index_unlisted_paths].sort()
    : [];
  const manualFindings = collectManualFindings(report);
  let automaticAction = null;

  if (unlistedPaths.length > 0) {
    const preview = inspectPreview(wikiRoot, unlistedPaths);
    if (preview.matches_expected) {
      const planId = createPlanId(wikiRoot, report, unlistedPaths, preview);
      automaticAction = {
        id: "repair-unlisted-index",
        requires_confirmation: true,
        plan_id: planId,
        index_unlisted_paths: unlistedPaths,
        preview_command: ["bash", LINT_FIX, wikiRoot, "--dry-run"],
        preview_output: preview.output,
        apply_command: [
          "node",
          __filename,
          "apply-index",
          wikiRoot,
          "--plan-id",
          planId,
          "--confirm"
        ]
      };
    } else {
      addFinding(
        manualFindings,
        preview.preview_failed ? "lint_fix_preview_failed" : "lint_fix_preview_mismatch",
        1,
        preview.preview_failed ? preview.failure_reason : preview.mismatch_reason
      );
    }
  }

  const route = automaticAction
    ? "index-repair"
    : manualFindings.length > 0
      ? "manual-review"
      : "no-action";

  return {
    schema_version: 1,
    wiki_root: wikiRoot,
    route,
    automatic_action: automaticAction,
    manual_findings: manualFindings
  };
}

function renderPlan(plan) {
  console.log("=== llm-wiki lint repair route ===");
  console.log("Route: " + plan.route);
  if (plan.automatic_action) {
    const action = plan.automatic_action;
    console.log("Automatic repair: " + action.id + " (user confirmation required)");
    console.log("Plan ID: " + action.plan_id);
    console.log("Unlisted pages:");
    for (const pagePath of action.index_unlisted_paths) {
      console.log("  - " + pagePath);
    }
    console.log("Preview:");
    console.log(action.preview_output || "  (no changes proposed)");
    console.log("Apply only after confirmation:");
    console.log("  " + action.apply_command.join(" "));
  }
  if (plan.manual_findings.length > 0) {
    console.log("Manual review findings:");
    for (const finding of plan.manual_findings) {
      console.log("  - " + finding.code + ": " + finding.count);
    }
  }
}

function applyIndexRepair(wikiRoot, plan, planId) {
  if (!plan.automatic_action || plan.route !== "index-repair") {
    return {
      action: "no-action",
      route: plan.route,
      manual_findings: plan.manual_findings
    };
  }
  if (!planId) {
    throw new Error("index-repair requires --plan-id from the current plan output");
  }
  if (plan.automatic_action.plan_id !== planId) {
    throw new Error("lint repair plan changed; run plan again and confirm the new preview");
  }

  const output = runCommand("bash", [LINT_FIX, wikiRoot]).trim();
  const verifiedReport = readLintReport(wikiRoot);
  const remaining = Number((verifiedReport.derived || {}).index_unlisted_count || 0);
  if (remaining !== 0) {
    throw new Error("index repair verification failed: " + remaining + " unlisted page(s) remain");
  }

  return {
    action: "index-repair-applied",
    repaired_paths: plan.automatic_action.index_unlisted_paths,
    lint_fix_output: output,
    verified_index_unlisted_count: remaining,
    remaining_manual_findings: collectManualFindings(verifiedReport)
  };
}

function renderApply(result) {
  if (result.action === "no-action") {
    console.log("No deterministic lint repair applies. Route: " + result.route);
    return;
  }

  console.log("Index repair applied and verified.");
  console.log("Repaired pages: " + result.repaired_paths.length);
  if (result.remaining_manual_findings.length > 0) {
    console.log("Remaining manual review findings:");
    for (const finding of result.remaining_manual_findings) {
      console.log("  - " + finding.code + ": " + finding.count);
    }
  }
}

function main(argv) {
  const options = parseArgs(argv);
  const report = readLintReport(options.wikiRoot);
  const plan = buildPlan(options.wikiRoot, report);

  if (options.command === "plan") {
    if (options.json) console.log(JSON.stringify(plan, null, 2));
    else renderPlan(plan);
    return;
  }

  const result = applyIndexRepair(options.wikiRoot, plan, options.planId);
  if (options.json) console.log(JSON.stringify(result, null, 2));
  else renderApply(result);
}

try {
  main(process.argv);
} catch (error) {
  console.error("ERROR: " + error.message);
  process.exitCode = 1;
}
