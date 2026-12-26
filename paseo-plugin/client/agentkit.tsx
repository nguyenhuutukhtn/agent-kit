import type { PluginScreenProps, PluginOpenScreenInput } from "@getpaseo/plugin/client";
import { openExternalUrl, useRpc } from "@getpaseo/plugin/client";
import { Icon, Markdown, Modal, ScrollView } from "@getpaseo/plugin/client/ui";
import { useQuery } from "@tanstack/react-query";
import { useEffect, useRef, useState } from "react";
import { Pressable, Text, View } from "react-native";
import { snapshotRpc, detailRpc, quotaRpc, tokensRpc } from "../shared/agentkit";
import type { Chain, Kind, Run } from "../shared/agentkit";
import { AnswerSheet } from "./answer";
import { ICON, KIND_ICON as KIND_ICON_FOR } from "./icons";
import { DANGER_TEXT, LOG, NOTE_TEXT, RING, STATUS, TYPE, ago, cap, clock, buildQuota, describeError, took } from "./status";
import { TokensSection } from "./tokens";
import { QuotaList } from "./quota";
import { TeamBoard } from "./team";
import { Shots } from "./shots";
import { Links } from "./links";
import { Focus, Pips, PrLink, PrPill, Pill, Stepper } from "./pipeline-ui";
import { pipelineView, recentLine } from "./pipeline";
import { Banner, Btn, Card, Chip, Head, KindIcon, MONO, More, Row, Tag } from "./ui";
import type { UI } from "./ui";

type Item = { id: string; kind: Kind; label: string; detail: string | null; repo: string | null; when: string | null; pipeline?: Chain["pipeline"] };
const useNow = (ms = 5000) => { const [now, set] = useState(Date.now()); useEffect(() => { const t = setInterval(() => set(Date.now()), ms); return () => clearInterval(t); }, [ms]); return now; };
const page = (compact: boolean) => ({ padding: compact ? 16 : 24, gap: 24, width: "100%" as const, maxWidth: 720, alignSelf: "center" as const });
const small = (ui: UI) => ({ fontSize: TYPE.sm, color: ui.theme.colors.foregroundMuted });
const owns = (chain: Chain, run: Run) => run.id === chain.id || run.id.startsWith(`${chain.id}-`);
const model = (r: Run | undefined) => (r ? [r.agent, r.model].filter(Boolean).join(" ") : "");

function Skeleton({ ui }: { ui: UI }) {
  const bar = (w: string | number, h: number) => ({ width: w as number, height: h, borderRadius: h / 2, backgroundColor: ui.theme.colors.surface2 });
  return <View accessibilityLabel="Loading" style={{ gap: 10 }}>{[0, 1, 2].map(i => <Card key={i} ui={ui}><View style={bar("45%", 14)} /><View style={bar("80%", 12)} /><View style={bar("100%", 4)} /></Card>)}</View>;
}

export function Main({ theme, layout, openScreen }: PluginScreenProps & { openScreen: (input: PluginOpenScreenInput) => void }) {
  const ui: UI = { theme, compact: layout.compact }, c = theme.colors;
  const snapshot = useRpc(snapshotRpc), quota = useRpc(quotaRpc), tokens = useRpc(tokensRpc);
  const tokenQuery = useQuery({ queryKey: ["agentkit", "tokens"], queryFn: () => tokens({}), refetchInterval: 60000, retry: 1 });
  const forceQuotaRef = useRef(false);
  const data = useQuery({ queryKey: ["agentkit", "snapshot"], queryFn: () => snapshot({}), refetchInterval: 5000, refetchIntervalInBackground: false, retry: 1 });
  const q = useQuery({
    queryKey: ["agentkit", "quota"],
    queryFn: () => {
      const force = forceQuotaRef.current;
      forceQuotaRef.current = false;
      return quota(force ? { force: true } : {});
    },
    refetchInterval: 300000,
    refetchIntervalInBackground: false,
    retry: 1,
  });
  const retryQuota = () => {
    forceQuotaRef.current = true;
    void q.refetch();
  };
  const now = useNow();
  const [repo, setRepo] = useState<string | null>(null);
  const [answering, setAnswering] = useState<string | null>(null);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  const [older, setOlder] = useState(false), [showSub, setShowSub] = useState(false), [subOpen, setSubOpen] = useState<Record<string, boolean>>({});
  const open = (id: string) => openScreen({ screenId: "detail", params: { id } });

  const runs = data.data?.runs ?? [], chains = data.data?.chains ?? [];
  const counts = new Map<string, number>();
  for (const r of [...runs, ...chains]) counts.set(r.repo || "unknown", (counts.get(r.repo || "unknown") || 0) + 1);
  for (const bucket of tokenQuery.data?.series.month ?? []) for (const project of bucket.projects) if (!counts.has(project.name)) counts.set(project.name, 0);
  const repos = [...counts.keys()].sort();
  const active = repo && counts.has(repo) ? repo : null;
  const inRepo = (r: { repo: string | null }) => !active || (r.repo || "unknown") === active;
  const waiting = runs.filter(r => r.waiting && inRepo(r));
  const runningChains = chains.filter(ch => ch.kind === "running" && inRepo(ch));
  const liveRuns = runs.filter(r => r.kind === "running" && !r.waiting && inRepo(r) && !chains.some(ch => ch.kind === "running" && owns(ch, r)));
  const runningRuns = liveRuns.filter(r => !r.subagent);
  const subGroups = [...new Set(liveRuns.filter(r => r.subagent).map(r => r.repo || "unknown"))].sort().map(name => ({ name, list: liveRuns.filter(r => r.subagent && (r.repo || "unknown") === name) }));
  const hiddenSub = runs.filter(r => r.subagent && !r.waiting && r.kind !== "running" && inRepo(r)).length;
  const finished: Item[] = [
    ...chains.filter(ch => ch.kind !== "running" && inRepo(ch)).map(ch => ({ id: ch.id, kind: ch.kind, label: ch.label, detail: ch.detail, repo: ch.repo, when: ch.phase_started || ch.started, pipeline: ch.pipeline })),
    ...runs.filter(r => !r.waiting && r.kind !== "running" && inRepo(r) && (showSub || !r.subagent) && !chains.some(ch => owns(ch, r))).map(r => ({ id: r.id, kind: r.kind, label: r.label, detail: r.detail, repo: r.repo, when: r.ended || r.started })),
  ].sort((a, b) => Date.parse(b.when || "") - Date.parse(a.when || ""));
  const runningCount = runningChains.length + runningRuns.length + subGroups.reduce((n, g) => n + g.list.length, 0);
  const total = waiting.length + runningCount + finished.length + hiddenSub;

  const dataAge = data.dataUpdatedAt ? now - data.dataUpdatedAt : 0;
  const stale = !!data.data && dataAge > 60000;
  const problem = describeError(data.error);
  const entries = buildQuota(q.data?.quota ?? []);
  const quotaError = q.data?.error ? describeError({ message: q.data.error }).line : q.error ? describeError(q.error).line : "";
  const answerRun = answering ? runs.find(r => r.id === answering && r.waiting) : undefined;

  return <ScrollView style={{ flex: 1, backgroundColor: c.surface0 }} contentContainerStyle={page(layout.compact)}>
    <View style={{ flexDirection: "row", alignItems: "center", gap: 4, marginBottom: -12 }}>
      <Text style={{ ...small(ui), flexGrow: 1 }}>{data.dataUpdatedAt ? `Updated ${ago(data.dataUpdatedAt, now)} ago` : ""}</Text>
      <Pressable accessibilityRole="button" accessibilityLabel="Refresh" onPress={() => { void data.refetch(); void q.refetch(); }} style={{ width: 44, height: 44, alignItems: "center", justifyContent: "center" }}><Icon icon={ICON.refresh} size={20} color={c.foreground} /></Pressable>
    </View>
    {(data.isError || stale) && <Banner ui={ui} kind="danger" icon={<Icon icon={ICON.offline} size={18} color={DANGER_TEXT} />} text={problem.schema ? problem.line : `Can't reach the daemon.${dataAge > 60000 ? ` Showing data from ${ago(data.dataUpdatedAt, now)} ago.` : data.data ? "" : problem.line ? ` ${problem.line}` : ""}`} action="Retry" onAction={() => void data.refetch()} />}
    {data.isLoading ? <Skeleton ui={ui} /> : <>
      <ScrollView horizontal showsHorizontalScrollIndicator={false} style={{ flexGrow: 0, marginHorizontal: layout.compact ? -16 : -24 }} contentContainerStyle={{ paddingHorizontal: layout.compact ? 16 : 24, gap: 8 }} accessibilityLabel="Repository filter">
        {[{ name: null as string | null, text: `All · ${runs.length + chains.length}` }, ...repos.map(name => ({ name, text: `${name} · ${counts.get(name)}` }))].map(chip => {
          const on = chip.name === active;
          return <Pressable key={chip.text} accessibilityRole="button" accessibilityState={{ selected: on }} onPress={() => setRepo(chip.name)} style={{ height: 44, paddingHorizontal: 16, borderRadius: 22, alignItems: "center", justifyContent: "center", backgroundColor: on ? c.foreground : c.surface1, borderWidth: on ? 0 : 1, borderColor: c.border }}>
            <Text style={{ fontSize: TYPE.sm, fontWeight: "500", color: on ? c.surface0 : c.foreground }}>{chip.text}</Text>
          </Pressable>;
        })}
      </ScrollView>
      {active && total === 0 && <Card ui={ui}><Text style={small(ui)}>No chains in <Text style={{ fontWeight: "700", color: c.foreground }}>{active}</Text> in the last 24 h.</Text></Card>}

      <TeamBoard ui={ui} chains={chains.filter(inRepo)} runs={runs.filter(inRepo)} hours={data.data?.activity} now={now} open={open} stats={data.data?.stats} feed={data.data?.feed} />

      <View style={{ gap: 10 }}>
        <Head ui={ui} title="Needs your answer" count={waiting.length || undefined} kind="needs-answer" />
        {waiting.length === 0 && <Card ui={ui}><View style={{ flexDirection: "row", alignItems: "center", gap: 12 }}>
          <KindIcon kind="ready" size={36} />
          <View style={{ flex: 1, gap: 2 }}><Text style={{ fontSize: TYPE.md, fontWeight: "600", color: c.foreground }}>Nothing needs your answer</Text>
            <Text style={small(ui)}>{`Checked ${ago(data.dataUpdatedAt, now)} ago · ${chains.filter(ch => ch.kind === "running").length} chains running`}</Text></View>
        </View></Card>}
        {waiting.map(r => { const wview = pipelineView(chains.find(ch => owns(ch, r))?.pipeline, "needs-answer"); return <Card key={r.id} ui={ui} border={STATUS["needs-answer"].border}>
          <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
            <Icon icon={ICON.chat} size={18} color={STATUS["needs-answer"].fg} />
            <Text style={{ flexShrink: 1, fontSize: TYPE.md, fontWeight: "600", color: c.foreground }}>{r.id}</Text>
            {r.repo && <Tag ui={ui} text={r.repo} />}
            <View style={{ flexGrow: 1 }} />
            <View style={{ height: 24, paddingHorizontal: 8, borderRadius: 12, backgroundColor: STATUS["needs-answer"].bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", color: STATUS["needs-answer"].fg }}>{`Waiting ${ago(r.asked || r.started, now)}`}</Text></View>
          </View>
          {wview ? <Focus ui={ui} view={wview} /> : <Text style={small(ui)}>{`${model(r)} · asked by the coder`}</Text>}
          <Text numberOfLines={2} style={{ fontSize: TYPE.md, lineHeight: 22, color: c.foreground }}>{r.question}</Text>
          <Btn ui={ui} label="Read and answer" variant="primary" onPress={() => setAnswering(r.id)} />
        </Card>; })}
      </View>

      {runningCount > 0 && <View style={{ gap: 10 }}>
        <Head ui={ui} title="Running" count={runningCount} kind="running" />
        {runningChains.map(ch => {
          const worker = runs.find(r => owns(ch, r) && r.kind === "running");
          const view = pipelineView(ch.pipeline, "running");
          return <Card key={ch.id} ui={ui} gap={12} onPress={() => open(ch.id)} label={`Open ${ch.id}`}>
            <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
              <View style={{ width: 10, height: 10, borderRadius: 5, backgroundColor: STATUS.running.fg }} />
              <Text style={{ flexShrink: 1, fontSize: TYPE.md, fontWeight: "600", color: c.foreground }}>{ch.id}</Text>
              {ch.repo && <Tag ui={ui} text={ch.repo} />}
              <Text style={{ ...small(ui), marginLeft: "auto" }}>{`${ago(ch.started, now)} total`}</Text>
            </View>
            {view ? <Focus ui={ui} view={view} /> : <Text style={small(ui)}>{[ch.detail || ch.label, worker ? model(worker) : ""].filter(Boolean).join(" · ")}</Text>}
          </Card>;
        })}
        {runningRuns.map(r => <Card key={r.id} ui={ui} onPress={() => open(r.id)} label={`Open ${r.id}`}>
          <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
            <View style={{ width: 10, height: 10, borderRadius: 5, backgroundColor: STATUS.running.fg }} />
            <Text style={{ flexShrink: 1, fontSize: TYPE.md, fontWeight: "600", color: c.foreground }}>{r.id}</Text>
            {r.repo && <Tag ui={ui} text={r.repo} />}
            <Text style={{ ...small(ui), marginLeft: "auto" }}>{`Running · ${ago(r.started, now)}`}</Text>
          </View>
          <Text style={small(ui)}>{model(r)}</Text>
        </Card>)}
        {subGroups.map(g => {
          const expanded = !!subOpen[g.name];
          const longest = Math.max(...g.list.map(x => Date.now() - Date.parse(x.started || "")).filter(Number.isFinite), 0);
          return <View key={g.name} style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, overflow: "hidden" }}>
            <Pressable accessibilityRole="button" accessibilityState={{ expanded }} onPress={() => setSubOpen({ ...subOpen, [g.name]: !expanded })} style={{ minHeight: 48, paddingHorizontal: 14, flexDirection: "row", alignItems: "center", gap: 8 }}>
              <View style={{ width: 10, height: 10, borderRadius: 5, backgroundColor: STATUS.running.fg }} />
              <Text style={{ flex: 1, fontSize: TYPE.sm, color: c.foreground }}>{`${g.name === "unknown" ? "PM" : `${g.name} PM`} \u00B7 ${g.list.length} Claude subagent${g.list.length === 1 ? "" : "s"} running \u00B7 ${ago(now - longest, now) || "0s"}`}</Text>
              <Icon icon={ICON.chevron} size={16} color={RING} />
            </Pressable>
            {expanded && g.list.map(x => <Row key={x.id} ui={ui}><Pressable accessibilityRole="button" accessibilityLabel={`Open ${x.id}`} onPress={() => open(x.id)} style={{ minHeight: 44, paddingHorizontal: 14, flexDirection: "row", alignItems: "center", gap: 8, backgroundColor: c.surface2 }}>
              <Text style={{ flex: 1, fontSize: TYPE.sm, color: c.foreground }}>{x.id}</Text><Text style={small(ui)}>{ago(x.started, now)}</Text>
            </Pressable></Row>)}
          </View>;
        })}
      </View>}

      <View style={{ gap: 10 }}>
        <Head ui={ui} title="Quota" right={q.data?.generated ? <Text style={{ fontSize: TYPE.xs, color: c.foregroundMuted }}>{`checked ${ago(q.data.generated, now)} ago`}</Text> : undefined} />
        {(q.data?.error || q.error) && <Banner ui={ui} text={/time/i.test(quotaError || "") ? "Quota check timed out after 40 s." : `Quota check failed. ${quotaError}`.trim()} action="Try again" onAction={retryQuota} />}
        {q.isLoading && <Skeleton ui={ui} />}
        {entries.some(section => section.entries.length > 0) && <QuotaList ui={ui} entries={entries} onRetry={retryQuota} />}
      </View>

      <TokensSection ui={ui} data={tokenQuery.data} loading={tokenQuery.isLoading} error={tokenQuery.error} retry={() => { void tokens({ force: true }).then(() => tokenQuery.refetch()); }} repo={active} selectRepo={setRepo} now={now} />

      {(finished.length > 0 || hiddenSub > 0) && <View style={{ gap: 10 }}>
        <Head ui={ui} title="Recent" right={!older && (finished.length > 5 || hiddenSub > 0) ? <Pressable accessibilityRole="button" onPress={() => setOlder(true)} style={{ minHeight: 44, justifyContent: "center" }}><Text style={{ fontSize: TYPE.sm, fontWeight: "500", color: c.accent }}>See all</Text></Pressable> : undefined} />
        {older && <Pressable accessibilityRole="checkbox" accessibilityState={{ checked: showSub }} onPress={() => setShowSub(!showSub)} style={{ minHeight: 44, flexDirection: "row", alignItems: "center", gap: 10 }}>
          <View style={{ width: 22, height: 22, borderRadius: 6, borderWidth: 1.5, borderColor: showSub ? c.accent : RING, backgroundColor: showSub ? c.accent : "transparent", alignItems: "center", justifyContent: "center" }}>{showSub && <Icon icon={ICON.check} size={14} color={c.accentForeground} />}</View>
          <Text style={{ fontSize: TYPE.sm, color: c.foreground }}>Show Claude subagents</Text>
        </Pressable>}
        <View style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, overflow: "hidden" }}>
          {(older ? finished : finished.slice(0, 5)).map((it, i, all) => { const rl = recentLine(it.pipeline, it.kind, it.label), pv = pipelineView(it.pipeline, it.kind); return <Row key={it.id} ui={ui} last={i === all.length - 1 && (older || finished.length <= 5)}>
            <Pressable accessibilityRole="button" accessibilityLabel={`Open ${it.id}`} onPress={() => open(it.id)} style={{ minHeight: 64, paddingVertical: 10, paddingLeft: 14, paddingRight: 12, flexDirection: "row", alignItems: "center", gap: 12 }}>
              <KindIcon kind={it.kind} />
              <View style={{ flex: 1, minWidth: 0, gap: 2 }}>
                <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
                  <Text style={{ flexShrink: 1, fontSize: TYPE.md, fontWeight: "600", color: c.foreground }}>{it.id}</Text>
                  {it.repo && <Tag ui={ui} text={it.repo} />}
                  {rl.pr && <View style={{ marginLeft: "auto" }}><PrPill pr={rl.pr} /></View>}
                </View>
                <Text style={small(ui)}>{[rl.head, it.pipeline ? "" : it.detail, it.pipeline ? "" : it.repo, ago(it.when, now)].filter(Boolean).join(" · ")}</Text>
                {it.kind === "ready" && pv && <Pips ui={ui} slots={pv.slots} />}
                {rl.reason !== "" && <Text numberOfLines={2} style={{ fontSize: TYPE.xs, lineHeight: 17, color: c.foregroundMuted }}>{rl.reason}</Text>}
              </View>
              <Icon icon={ICON.chevron} size={18} color={RING} />
            </Pressable>
          </Row>; })}
          {!older && finished.length > 5 && <More ui={ui} label={`Show ${finished.length - 5} older`} onPress={() => setOlder(true)} />}
        </View>
      </View>}
    </>}
    {answerRun && <AnswerSheet ui={ui} run={answerRun} draft={drafts[answerRun.id] || ""} setDraft={text => setDrafts(prev => ({ ...prev, [answerRun.id]: text }))} onClose={() => setAnswering(null)} onSent={() => void data.refetch()} />}
  </ScrollView>;
}

const SENTENCE: Record<string, (n: { fix: number; design: number }, detail: string | null) => string> = {
  design: ({ fix, design }) => `Reviewer asked for a fix with ${fix} precise findings and ${design} design questions. Your PM session decides them, then routes the fix. Nothing to answer from the phone.`,
  "verify failed": () => "A Verify check failed. Your PM session reads the log, then decides whether to fix or retry. Nothing to answer from the phone.",
  "unclear findings": () => "The reviewer asked for a fix without precise findings. Your PM session decides the next step. Nothing to answer from the phone.",
};
function sentence(kind: Kind, detail: string | null, n: { fix: number; design: number }): string {
  if (kind === "running") return `Working on the ${detail || "current"} step. Nothing to do from the phone.`;
  if (kind === "needs-answer") return "A worker is waiting for your answer. Open the overview to read and answer.";
  if (kind === "ready") return "Checks passed and the review is clean. Ready for your PM to close.";
  if (kind === "needs-pm") return (SENTENCE[detail || ""] || (() => "Your PM session decides the next step. Nothing to answer from the phone."))(n, detail);
  return `The chain stopped${detail ? `: ${detail}` : ""}. Your PM session decides the next step.`;
}

export function Detail({ theme, layout, params }: PluginScreenProps) {
  const ui: UI = { theme, compact: layout.compact }, c = theme.colors;
  const detail = useRpc(detailRpc), snapshot = useRpc(snapshotRpc);
  const id = typeof params.id === "string" ? params.id : "";
  const data = useQuery({ queryKey: ["agentkit", "detail", id], queryFn: () => detail({ id }), enabled: !!id, refetchInterval: 5000, refetchIntervalInBackground: false, retry: 1 });
  const [all, setAll] = useState(false), [full, setFull] = useState(false), [brief, setBrief] = useState(false), [doc, setDoc] = useState<null | "review" | "report">(null);
  const d = data.data;
  const row = d?.chain || d?.run || null;
  const heldChain = !!d?.chain && (d.chain.phase === "held" || !!d.chain.pipeline?.stages.some(x => x.status === "held"));
  const snap = useQuery({ queryKey: ["agentkit", "snapshot"], queryFn: () => snapshot({}), enabled: !!d?.chain, refetchInterval: 5000, refetchIntervalInBackground: false, retry: 1 });
  const findings = d?.findings ?? [];
  const counts = { fix: findings.filter(f => !f.design).length, design: findings.filter(f => f.design).length };
  const lines = (d?.log_tail || "").replace(/\n$/, "").split("\n").filter((_, i, a) => a.length > 1 || a[0] !== "");
  const lastLines = lines.slice(-8);
  const heldName = d?.chain?.pipeline?.stages.find(x => x.status === "held")?.name;
  const owned = d?.chain ? (snap.data?.runs ?? []).filter(r => r.waiting && owns(d.chain!, r)) : [];
  const waitingRun = d?.run?.waiting ? d.run : owned.find(r => r.id === `${id}-${heldName}`) || owned.find(r => r.id === id) || owned[0] || null;
  const kind: Kind = heldChain && (row?.kind === "running" || !!waitingRun) ? "needs-answer" : row?.kind || "running";
  const s = STATUS[kind];
  const pv = pipelineView(d?.chain?.pipeline, kind);
  const [answering, setAnswering] = useState(false), [draft, setDraft] = useState("");
  return <ScrollView style={{ flex: 1, backgroundColor: c.surface0 }} contentContainerStyle={page(layout.compact)}>
    {data.error && <Banner ui={ui} kind="danger" text={describeError(data.error).schema ? describeError(data.error).line : describeError(data.error).line || "Could not load this item."} action="Retry" onAction={() => void data.refetch()} />}
    {data.isLoading && <Skeleton ui={ui} />}
    {answering && waitingRun && <AnswerSheet ui={ui} run={waitingRun} draft={draft} setDraft={setDraft} onClose={() => setAnswering(false)} onSent={() => void data.refetch()} />}
    {d && row && <>
      <Card ui={ui} border={s.border} gap={10}>
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
          <Chip ui={ui} kind={kind} text={kind === "needs-answer" ? "Needs your answer" : row.label} />
          {row.detail && kind !== "needs-answer" && <Text style={{ fontSize: TYPE.sm, color: c.foreground }}>{row.detail}</Text>}
        </View>
        <Text style={{ fontSize: TYPE.md, lineHeight: 22, color: c.foreground }}>{sentence(kind, row.detail, counts)}</Text>
        {pv && (kind === "needs-pm" || kind === "failed") && pv.reason !== "" && <View style={{ padding: 10, borderRadius: 10, backgroundColor: s.bg }}><Text selectable style={{ fontSize: TYPE.sm, lineHeight: 20, color: kind === "failed" ? DANGER_TEXT : NOTE_TEXT }}>{pv.reason}</Text></View>}
        {pv && kind === "ready" && pv.pr && <PrLink pr={pv.pr} text={pv.pr.label === "Open pull request" ? "Open pull request ›" : `Open ${pv.pr.label} in browser ›`} />}
        <View style={{ flexDirection: "row", flexWrap: "wrap", alignItems: "center", columnGap: 14, rowGap: 6 }}>
          {pv && pv.fix >= 1 && <Pill ui={ui} tone="loop" text={`Fix #${pv.fix}`} />}
          {[row.repo, d.chain ? (clock(d.chain.started) ? `started ${clock(d.chain.started)}` : "") : (clock(d.run?.started ?? null) ? `started ${clock(d.run?.started ?? null)}` : ""), d.chain && kind !== "running" ? (took(d.chain.started, d.chain.phase_started) ? `took ${took(d.chain.started, d.chain.phase_started)}` : "") : ""].filter(Boolean).map(t => <Text key={t} style={small(ui)}>{t}</Text>)}
          <Text style={{ fontFamily: MONO, fontSize: TYPE.xs, color: c.foregroundMuted }}>{d.chain?.state || d.run?.status}</Text>
        </View>
      </Card>

      {d.brief && <View style={{ gap: 10 }}>
        <Head ui={ui} title="📋 Task file (brief)" />
        <Pressable accessibilityRole="button" accessibilityLabel="Open task file" onPress={() => setBrief(true)} style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: "#C4B5FD", borderLeftWidth: 6, borderLeftColor: "#6D28D9", borderRadius: 14, padding: 14, gap: 8 }}>
          <Text numberOfLines={8} style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{d.brief.split("\n").filter(l => l.trim()).slice(0, 8).join("\n")}</Text>
          <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: "#6D28D9" }}>Open full task file ›</Text>
        </Pressable>
      </View>}

      {d.route && <View style={{ backgroundColor: "#F5F3FF", borderWidth: 1, borderColor: "#C4B5FD", borderRadius: 14, padding: 14, gap: 6 }}>
        <Text style={{ fontSize: TYPE.md, fontWeight: "700", color: "#5B21B6" }}>🧠 Why these agents</Text>
        <Text style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{`💻 Developer: ${d.route.coder} (${d.route.coder_vendor})${d.route.size ? ` — size ${d.route.size}${d.route.lane === "quick" ? ", quick lane" : ""}: ${d.route.size === "S" ? "small task with an existing pattern → cheaper, fast model" : d.route.size === "L" ? "large task → strongest model" : "medium task → balanced model"}` : ""}`}</Text>
        <Text style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{d.route.reviewer ? `🔍 Reviewer: ${d.route.reviewer} (${d.route.reviewer_vendor})${d.route.reviewer_vendor !== d.route.coder_vendor ? " — a different AI vendor checks the work" : ""}` : "🔍 No AI review: quick lane, checks + PM read the diff"}</Text>
      </View>}
      {(d.timing || d.cost || d.bug) && <View style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, padding: 14, gap: 10 }}>
        {d.bug && <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>
          <Pressable disabled={!d.bug.url} onPress={() => d.bug?.url?.startsWith("https://") && void openExternalUrl(d.bug.url)} style={{ height: 28, paddingHorizontal: 10, borderRadius: 14, backgroundColor: "#FEE2E2", justifyContent: "center" }}>
            <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: "#991B1B" }}>{`🐞 Meegle bug ${d.bug.id ?? ""}${d.bug.url ? " ›" : ""}`}</Text></Pressable>
          <Text style={{ fontSize: TYPE.sm, color: d.bug.qc_posted ? "#166534" : c.foregroundMuted }}>{d.bug.qc_posted ? "✅ Fix report sent to QC" : "bug → fix → merge request"}</Text>
        </View>}
        {d.timing && <View style={{ gap: 6 }}>
          <Text style={{ fontSize: TYPE.sm, fontWeight: "700", color: c.foreground }}>{`⏱ ${Math.round(d.timing.total)} min from start to ready`}</Text>
          <View style={{ flexDirection: "row", height: 22, borderRadius: 6, overflow: "hidden" }}>
            {d.timing.steps.map(st => <View key={st.name} style={{ flex: Math.max(st.minutes, 0.5), backgroundColor: ({ Code: "#3B82F6", Verify: "#14B8A6", Review: "#F97316", Fix: "#6366F1" } as Record<string, string>)[st.name] || "#9CA3AF", justifyContent: "center", paddingHorizontal: 4 }}>
              <Text numberOfLines={1} style={{ fontSize: 11, fontWeight: "700", color: "#FFFFFF" }}>{`${st.name} ${Math.round(st.minutes)}m`}</Text></View>)}
          </View>
        </View>}
        {d.cost && <Text style={{ fontSize: TYPE.sm, color: c.foreground }}>{`💰 AI usage: ${d.cost}`}</Text>}
      </View>}
      {(d.review || d.report) && <View style={{ flexDirection: "row", gap: 10, flexWrap: "wrap" }}>
        {d.review && <Pressable accessibilityRole="button" onPress={() => setDoc("review")} style={{ flexGrow: 1, flexBasis: 160, minHeight: 64, borderRadius: 14, padding: 12, gap: 2, backgroundColor: "#FFF7ED", borderWidth: 1, borderColor: "#FDBA74" }}>
          <Text style={{ fontSize: TYPE.md, fontWeight: "700", color: "#C2410C" }}>🔍 Review report</Text>
          <Text numberOfLines={1} style={{ fontSize: 12, color: "#9A3412" }}>{d.review.split("\n")[0].replace(/\*\*/g, "")}</Text>
        </Pressable>}
        {d.report && <Pressable accessibilityRole="button" onPress={() => setDoc("report")} style={{ flexGrow: 1, flexBasis: 160, minHeight: 64, borderRadius: 14, padding: 12, gap: 2, backgroundColor: "#EFF6FF", borderWidth: 1, borderColor: "#93C5FD" }}>
          <Text style={{ fontSize: TYPE.md, fontWeight: "700", color: "#1D4ED8" }}>💻 Developer report</Text>
          <Text numberOfLines={1} style={{ fontSize: 12, color: "#1E40AF" }}>{(d.report.split("\n").find(l => l.startsWith("Result:")) || "What the coder did and verified").slice(0, 90)}</Text>
        </Pressable>}
      </View>}
      {d.chain && <Links ui={ui} id={id} />}
      {d.shots && d.shots.length > 0 && <Shots ui={ui} id={id} shots={d.shots} />}

      {d.chain && pv && <View style={{ gap: 10 }}>
        <Head ui={ui} title="Pipeline" right={pv.fix >= 1 ? <Pill ui={ui} tone="loop" text={`Fix #${pv.fix}`} /> : undefined} />
        <Stepper ui={ui} pipeline={d.chain.pipeline!} kind={kind} now={Date.now()} reason={pv.reason} onAnswer={waitingRun ? () => setAnswering(true) : undefined} />
      </View>}

      {findings.length > 0 && <View style={{ gap: 10 }}>
        <Head ui={ui} title="Findings" right={<Text style={small(ui)}>{`${counts.fix} fix · ${counts.design} design`}</Text>} />
        <View style={{ backgroundColor: c.surface1, borderWidth: 1, borderColor: c.border, borderRadius: 14, overflow: "hidden" }}>
          {(all ? findings : findings.slice(0, 3)).map((f, i, list) => <Row key={i} ui={ui} last={i === list.length - 1 && (all || findings.length <= 3)}><View style={{ paddingVertical: 12, paddingHorizontal: 14, gap: f.design ? 6 : 4 }}>
            {f.design && <View style={{ alignSelf: "flex-start", height: 20, paddingHorizontal: 6, borderRadius: 5, backgroundColor: STATUS["needs-pm"].bg, justifyContent: "center" }}><Text style={{ fontSize: TYPE.xs, fontWeight: "600", letterSpacing: 0.4, color: STATUS["needs-pm"].fg }}>DESIGN QUESTION</Text></View>}
            {f.where && <Text selectable style={{ fontFamily: MONO, fontSize: TYPE.xs, color: c.foregroundMuted }}>{f.where}</Text>}
            <Text selectable style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{f.text}</Text>
          </View></Row>)}
          {!all && findings.length > 3 && <More ui={ui} label={`Show all ${findings.length}`} onPress={() => setAll(true)} />}
        </View>
      </View>}

      {(lines.length > 0 || d.log_note) && <View style={{ gap: 10 }}>
        <Head ui={ui} title="Log tail" right={lines.length > 0 ? <Text style={small(ui)}>{`last ${lastLines.length} of ${lines.length} lines`}</Text> : undefined} />
        {d.log_note && <Text style={small(ui)}>{d.log_note}</Text>}
        {lines.length > 0 && <ScrollView horizontal style={{ backgroundColor: LOG.bg, borderRadius: 14 }} contentContainerStyle={{ padding: 14 }}>
          <Text selectable style={{ fontFamily: MONO, fontSize: TYPE.xs, lineHeight: 19, color: LOG.fg }}>{lastLines.join("\n")}</Text>
        </ScrollView>}
        {(d.summary || lines.length > 0) && <Btn ui={ui} label="Show full log and summary" onPress={() => setFull(true)} />}
      </View>}
    </>}
    {d && !row && <Banner ui={ui} text={`No run or chain named ${id}.`} />}
    {doc && d && <Modal title={`${id} · ${doc === "review" ? "review report" : "developer report"}`} open onOpenChange={o => !o && setDoc(null)}>
      <Modal.Content contentContainerStyle={{ padding: 16, gap: 16 }}><Markdown>{(doc === "review" ? d.review : d.report) || ""}</Markdown></Modal.Content>
    </Modal>}
    {brief && d?.brief && <Modal title={`${id} · task file`} open onOpenChange={setBrief}>
      <Modal.Content contentContainerStyle={{ padding: 16, gap: 16 }}><Markdown>{d.brief}</Markdown></Modal.Content>
    </Modal>}
    {full && d && <Modal title={id} open onOpenChange={setFull}>
      <Modal.Content contentContainerStyle={{ padding: 16, gap: 16 }}>
        {d.summary ? <Markdown>{d.summary}</Markdown> : null}
        {d.log_tail ? <ScrollView horizontal style={{ backgroundColor: LOG.bg, borderRadius: 14 }} contentContainerStyle={{ padding: 14 }}><Text selectable style={{ fontFamily: MONO, fontSize: TYPE.xs, lineHeight: 19, color: LOG.fg }}>{d.log_tail}</Text></ScrollView> : null}
      </Modal.Content>
    </Modal>}
  </ScrollView>;
}
