#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
if [ ! -d "$ROOT/paseo-plugin/node_modules" ]; then
    echo "skip: no node_modules"; exit 0
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/paseo-pipeline.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

printf '{"extends":"%s/paseo-plugin/tsconfig.server.json","include":["%s/paseo-plugin/client/pipeline.ts"],"compilerOptions":{"rootDir":"%s/paseo-plugin","typeRoots":["%s/paseo-plugin/node_modules/@types"]}}\n' "$ROOT" "$ROOT" "$ROOT" "$ROOT" >"$TMP/config.json"
"$ROOT/paseo-plugin/node_modules/.bin/tsc" -p "$TMP/config.json" --outDir "$TMP/dist" --noEmit false
printf '{"type":"module"}\n' >"$TMP/dist/package.json"
sed -i 's#"./status"#"./status.js"#' "$TMP/dist/client/pipeline.js"

cat >"$TMP/test.mjs" <<'MJS'
import assert from "node:assert";
const v = await import("./dist/client/pipeline.js");
const st = (name, status, o = {}) => ({ name, status, agent: null, model: null, account: null, started: null, ended: null, attempt: 1, edge: null, question: null, reason: null, url: null, ...o });
const full = (m = {}) => ({ code: st("code", "pass"), verify: st("verify", "pass"), test: st("test", "pass"), review: st("review", "pass"), join: st("join", "pass"), check: st("check", "pass"), pr: st("pr", "pending", { url: null }), ...m });
const pipe = (m = {}, extra = {}) => ({ fix_rounds: 0, reason: null, stages: Object.values(full(m)).filter(Boolean), ...extra });
const pips = (view) => view.slots.map(s => s.kind === "single" ? `${s.pip.name}:${s.pip.status}` : `[${s.test?.status}/${s.review?.status}]`).join(" ");
const tests = [];
const test = (name, fn) => tests.push([name, fn]);

test("1 running: single stage, pool-wait edge, pips", () => {
  const p = pipe({ code: st("code", "running", { agent: "agy", model: "gemini-4-pro", account: "acc2", edge: "pool-wait" }), verify: st("verify", "pending"), test: st("test", "pending"), review: st("review", "pending"), join: st("join", "pending"), check: st("check", "pending") });
  const w = v.pipelineView(p, "running");
  assert.equal(w.now, "Now: code (running)");
  assert.equal(w.modelLine, "agy · gemini-4-pro (acc2) · pool-wait");
  assert.equal(pips(w), "code:running verify:pending [pending/pending] check:pending pr:pending");
});
test("1 running: fork review active, test passed, no quality pip", () => {
  const p = pipe({ review: st("review", "running", { agent: "claude", model: "sonnet", account: "-" }), join: st("join", "pending"), check: st("check", "pending") });
  const w = v.pipelineView(p, "running");
  assert.equal(w.now, "Now: review (running) · test passed");
  assert.equal(w.modelLine, "claude · sonnet");
  assert.ok(!pips(w).includes("quality"));
});
test("1 running: both fork branches", () => {
  const p = pipe({ test: st("test", "running", { agent: "codex", model: "gpt-5" }), review: st("review", "running", { agent: "claude", model: "sonnet", account: "main" }), join: st("join", "pending") });
  const w = v.pipelineView(p, "running");
  assert.equal(w.now, "Now: test & review (running)");
  assert.equal(w.modelLine, "test: codex · gpt-5 · rev: claude · sonnet (main)");
});
test("2 held: question stage, amber pip, answer text", () => {
  const p = pipe({ code: st("code", "held", { agent: "agy", model: "gemini-4", account: "acc1", question: "Rotate token?" }), verify: st("verify", "pending") });
  const w = v.pipelineView(p, "needs-answer");
  assert.equal(w.now, "Now: code (waiting for answer)");
  assert.equal(w.held.question, "Rotate token?");
  assert.equal(pips(w).split(" ")[0], "code:held");
  assert.equal(v.pipLabel(w.slots).split(",")[0], "code waiting for answer");
});
test("9 harness hold: held stage under NEEDS-PM is amber needs-pm, waiting run keeps held", () => {
  const p = pipe({ code: st("code", "held", { agent: "agy", model: "gemini-4", question: "Rotate token?" }), verify: st("verify", "pending") });
  assert.equal(pips(v.pipelineView(p, "needs-pm")).split(" ")[0], "code:needs-pm");
  assert.equal(v.stageStatus(p.stages[0], "needs-pm", null), "needs-pm");
  assert.equal(v.stageStatus(p.stages[0], "needs-answer", null), "held");
});
test("3 needs-pm: reason, halted stage with edge, recent line", () => {
  const p = pipe({ quality: undefined, check: st("check", "pending") }, { reason: "Diff exceeded threshold with 2 design Qs" });
  p.stages.splice(5, 0, st("quality", "fail", { edge: "quality-block" }));
  const w = v.pipelineView(p, "needs-pm");
  assert.equal(w.halted.name, "quality");
  assert.equal(w.reason, "Diff exceeded threshold with 2 design Qs");
  assert.ok(pips(w).includes("quality:needs-pm"));
  const r = v.recentLine(p, "needs-pm", "Needs PM");
  assert.equal(r.head, "Needs PM · quality [quality-block]");
  assert.equal(r.reason, "Diff exceeded threshold with 2 design Qs");
  assert.ok(v.isHaltEdge("quality-block") && !v.isHaltEdge("size-S"));
});
test("4 fix loop: Fix #n and attempt, downstream pending", () => {
  const p = pipe({ code: st("code", "running", { attempt: 2, agent: "agy", model: "gemini-4-pro" }), verify: st("verify", "pending"), test: st("test", "pending"), review: st("review", "pending"), join: st("join", "pending"), check: st("check", "pending") }, { fix_rounds: 1 });
  const w = v.pipelineView(p, "running");
  assert.equal(w.now, "Now: code · Fix #1 (attempt 2)");
  assert.equal(w.fix, 1);
  assert.equal(v.pipelineView(pipe({ code: st("code", "running") }, { fix_rounds: 2 }), "running").now, "Now: code · Fix #2");
});
test("5 ready: PR number from GitHub and GitLab urls, pill short", () => {
  const p = pipe({ pr: st("pr", "pass", { url: "https://github.com/o/r/pull/84" }) });
  const w = v.pipelineView(p, "ready");
  assert.equal(w.pr.label, "PR #84");
  assert.equal(v.recentLine(p, "ready", "Ready").pr.short, "PR #84");
  assert.equal(v.prFromUrl("https://gitlab.com/g/p/-/merge_requests/12").label, "MR !12");
  assert.equal(v.prFromUrl("https://example.com/x").label, "Open pull request");
  assert.equal(v.prFromUrl("http://github.com/o/r/pull/1"), null);
  assert.equal(v.prFromUrl(null), null);
});
test("6 failed: reason from top level or failed stage, red pip", () => {
  const p = pipe({ verify: st("verify", "fail", { reason: "Unit tests failed in auth/refresh_test.go" }), test: st("test", "pending"), review: st("review", "pending"), join: st("join", "pending"), check: st("check", "pending") });
  const w = v.pipelineView(p, "failed");
  assert.equal(w.halted.name, "verify");
  assert.equal(w.reason, "Unit tests failed in auth/refresh_test.go");
  assert.ok(pips(w).includes("verify:fail"));
  assert.equal(v.recentLine(p, "failed", "Failed").head, "Failed · verify");
});
test("7 skipped: pip, step row status, duration word", () => {
  const p = pipe({ quality: undefined });
  p.stages.splice(5, 0, st("quality", "skipped", { edge: "diff-below-threshold" }));
  const w = v.pipelineView(p, "ready");
  assert.ok(pips(w).includes("quality:skipped"));
  const row = v.stepRows(p, "ready").find(r => r.kind === "single" && r.stage.name === "quality");
  assert.equal(row.status, "skipped");
  assert.equal(v.duration(row.stage, row.status, 0), "skipped");
  assert.equal(v.duration(st("check", "pending"), "pending", 0), "pending");
});
test("8 empty / unusable pipeline -> null view", () => {
  assert.equal(v.pipelineView(null, "running"), null);
  assert.equal(v.pipelineView(undefined, "running"), null);
  assert.equal(v.pipelineView({ stages: [] }, "running"), null);
  assert.equal(v.recentLine(null, "ready", "Ready").head, "Ready");
});
test("old format: no pr stage, no reason, no fix_rounds, absent fields", () => {
  const p = { stages: [{ name: "code", status: "pass" }, { name: "verify", status: "pass" }, { name: "review", status: "running" }, { name: "check", status: "pending" }] };
  const w = v.pipelineView(p, "running");
  assert.equal(w.now, "Now: review (running)");
  assert.equal(w.fix, 0); assert.equal(w.reason, ""); assert.equal(w.pr, null);
  assert.equal(pips(w), "code:pass verify:pass [undefined/running] check:pending");
  const rows = v.stepRows(p, "running");
  assert.deepEqual(rows.map(r => r.kind), ["single", "single", "single", "single"]);
  assert.equal(v.recentLine(p, "ready", "Ready").pr, null);
});
test("stepper rows: fork collapses test/review, join stays", () => {
  const rows = v.stepRows(pipe(), "ready");
  assert.deepEqual(rows.map(r => r.kind === "fork" ? "fork" : r.stage.name), ["code", "verify", "fork", "join", "check", "pr"]);
});
test("pm-fixed stage renders as passed", () => {
  const p = pipe({ code: st("code", "pm-fixed", { edge: "pm-commits", started: "2026-12-26T10:00:00Z", ended: "2026-12-26T10:02:00Z" }) });
  assert.ok(pips(v.pipelineView(p, "ready")).startsWith("code:pass"));
  const row = v.stepRows(p, "ready")[0];
  assert.equal(row.status, "pass");
  assert.equal(v.duration(row.stage, row.status, 0), "2m");
});
test("model/account: dash and empty account omitted", () => {
  assert.equal(v.accountText(st("code", "pass", { agent: "claude", model: "opus", account: "-" })), "claude · opus");
  assert.equal(v.accountText(st("code", "pass", { agent: "agy", model: "g", account: "acc1" })), "agy · g (acc1)");
  assert.equal(v.accountText(st("code", "pass")), "");
});

let failed = 0;
for (const [name, fn] of tests) {
  try { fn(); console.log("ok - " + name); } catch (e) { failed++; console.error("FAIL - " + name + ": " + e.message); }
}
if (failed) process.exit(1);
MJS
(cd "$TMP" && node test.mjs)
