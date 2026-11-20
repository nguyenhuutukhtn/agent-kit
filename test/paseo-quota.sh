#!/usr/bin/env bash
export AGENT_KIT_JAIL=off
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)

if [ ! -d "$ROOT/paseo-plugin/node_modules" ]; then
  echo "skip: no node_modules"
  exit 0
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/paseo-quota.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/bin"
export AGENT_KIT_BIN_DIR="$TMP/bin"
export FAKE_COUNT_FILE="$TMP/fake_count"
export FAKE_FAIL_FILE="$TMP/fake_fail"

printf '0' > "$FAKE_COUNT_FILE"

cat > "$TMP/bin/agent-kit" <<'SH'
#!/usr/bin/env bash
count_file="${FAKE_COUNT_FILE:-}"
count=0
if [ -n "$count_file" ] && [ -f "$count_file" ]; then
  count=$(cat "$count_file")
fi
count=$((count + 1))
if [ -n "$count_file" ]; then
  printf '%s' "$count" > "$count_file"
fi

if [ -n "${FAKE_FAIL_FILE:-}" ] && [ -f "$FAKE_FAIL_FILE" ]; then
  now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
  cat <<EOF
{
  "generated": "$now",
  "quota": [],
  "error": "fake quota check failed"
}
EOF
  exit 0
fi

sleep 1

now=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
cat <<EOF
{
  "generated": "$now",
  "quota": [
    {
      "pool": "test-pool",
      "account": "acc-$count",
      "window": "day",
      "remaining": 100,
      "reset": "soon"
    }
  ]
}
EOF
SH
chmod +x "$TMP/bin/agent-kit"

"$ROOT/paseo-plugin/node_modules/.bin/tsc" -p "$ROOT/paseo-plugin/tsconfig.server.json" --outDir "$TMP/dist" --noEmit false
printf '{"type":"module"}\n' > "$TMP/package.json"
printf '{"type":"module"}\n' > "$TMP/dist/package.json"

cat > "$TMP/test.mjs" <<'MJS'
import assert from "node:assert";
import fs from "node:fs";
import { quota, _test } from "./dist/server/agentkit.js";

const countFile = process.env.FAKE_COUNT_FILE;
const failFile = process.env.FAKE_FAIL_FILE;

function getCount() {
  if (!fs.existsSync(countFile)) return 0;
  return parseInt(fs.readFileSync(countFile, "utf-8").trim() || "0", 10);
}

function setCount(n) {
  fs.writeFileSync(countFile, String(n));
}

function setFail(fail) {
  if (fail) {
    fs.writeFileSync(failFile, "1");
  } else if (fs.existsSync(failFile)) {
    fs.unlinkSync(failFile);
  }
}

async function run() {
  // Test 1: First call with no cache waits for fake and returns its rows;
  // second call right after returns in < 200 ms without new fake invocation.
  _test.reset();
  setCount(0);
  setFail(false);

  const t0 = Date.now();
  const res1 = await quota();
  const d0 = Date.now() - t0;
  assert(d0 >= 800, `first call should wait ~1s, took ${d0}ms`);
  assert.strictEqual(getCount(), 1, "first call should invoke fake once");
  assert(Array.isArray(res1.quota) && res1.quota.length > 0, "first call should return rows");
  assert.strictEqual(res1.quota[0].account, "acc-1");

  const t1 = Date.now();
  const res2 = await quota();
  const d1 = Date.now() - t1;
  assert(d1 < 200, `second call should return in < 200 ms, took ${d1}ms`);
  assert.strictEqual(getCount(), 1, "second call should not start new invocation");
  assert.strictEqual(res2.quota[0].account, "acc-1");
  console.log("ok first call waits and second call returns cached in < 200ms");

  // Test 2: Three concurrent calls with no cache cause exactly one fake invocation.
  _test.reset();
  setCount(0);
  setFail(false);

  const [c1, c2, c3] = await Promise.all([quota(), quota(), quota()]);
  assert.strictEqual(getCount(), 1, "three concurrent calls should cause exactly one invocation");
  assert.strictEqual(c1.quota[0].account, "acc-1");
  assert.strictEqual(c2.quota[0].account, "acc-1");
  assert.strictEqual(c3.quota[0].account, "acc-1");
  console.log("ok three concurrent calls cause exactly one invocation");

  // Test 3: With the cache older than 120 s (staleness injectable via test hook),
  // a call returns the old value at once and one background invocation follows;
  // next call returns the new value.
  _test.setLastTime(Date.now() - 130000);
  const t2 = Date.now();
  const staleRes = await quota();
  const d2 = Date.now() - t2;
  assert(d2 < 200, `stale call should return immediately, took ${d2}ms`);
  assert.strictEqual(staleRes.quota[0].account, "acc-1", "should return old value at once");

  const inflight = _test.getCache().inFlight;
  assert(inflight, "background refresh should be in flight");
  await inflight;
  assert.strictEqual(getCount(), 2, "one background invocation should follow");

  const nextRes = await quota();
  assert.strictEqual(nextRes.quota[0].account, "acc-2", "next call should return new value");
  console.log("ok stale cache returns old value at once and background refresh updates cache");

  // Test 4: A failing fake after a good value: call returns old rows with error set;
  // no good value: call rejects.
  // In-band failure shape: exits 0 with { quota: [], error: "..." }
  setFail(true);
  const failRes = await quota({ force: true });
  assert.strictEqual(failRes.quota[0].account, "acc-2", "failing fake should preserve old rows");
  assert.strictEqual(failRes.quota.length, 1, "failing fake should not overwrite rows with empty array");
  assert(typeof failRes.error === "string" && failRes.error.includes("fake quota check failed"), `error should be set, got ${failRes.error}`);

  // Background refresh failure preserves old rows with error set:
  setFail(false);
  const freshRes = await quota({ force: true });
  assert.strictEqual(freshRes.error, undefined);
  const goodAccount = freshRes.quota[0].account;
  setFail(true);
  _test.setLastTime(Date.now() - 130000);
  const staleCall = await quota();
  assert.strictEqual(staleCall.error, undefined);
  const bgInflight = _test.getCache().inFlight;
  assert(bgInflight, "background refresh should be running");
  await bgInflight;
  const afterBgFail = await quota();
  assert.strictEqual(afterBgFail.quota[0].account, goodAccount, "cached rows survive background failure");
  assert.strictEqual(afterBgFail.quota.length, 1, "cached rows not overwritten by empty array");
  assert(typeof afterBgFail.error === "string" && afterBgFail.error.includes("fake quota check failed"));

  // With no good value: call rejects:
  _test.reset();
  let rejected = false;
  try {
    await quota();
  } catch (err) {
    rejected = true;
    assert(err.message.includes("fake quota check failed"), `expected rejection message, got: ${err.message}`);
  }
  assert(rejected, "call with no good value should reject");
  setFail(false);
  console.log("ok failing fake after good value returns old rows with error; no good value rejects");

  // Test 5: force: true returns the fresh result.
  _test.reset();
  setCount(0);
  const initial = await quota();
  assert.strictEqual(initial.quota[0].account, "acc-1");
  assert.strictEqual(getCount(), 1);

  const cached = await quota();
  assert.strictEqual(cached.quota[0].account, "acc-1");
  assert.strictEqual(getCount(), 1);

  const forced = await quota({ force: true });
  assert.strictEqual(forced.quota[0].account, "acc-2");
  assert.strictEqual(getCount(), 2);
  console.log("ok force: true returns fresh result");

  console.log("all paseo-quota tests passed");
}

run().catch((err) => {
  console.error("Test failed:", err);
  process.exit(1);
});
MJS

(cd "$TMP" && node test.mjs)
