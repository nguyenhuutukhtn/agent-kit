import { useRpc } from "@getpaseo/plugin/client";
import { Icon, Modal, TextInput, useToast } from "@getpaseo/plugin/client/ui";
import { useMutation } from "@tanstack/react-query";
import { useState } from "react";
import { Text, View, Pressable } from "react-native";
import { answerRpc } from "../shared/agentkit";
import type { Run } from "../shared/agentkit";
import { ICON } from "./icons";
import { NOTE_TEXT, STATUS, TYPE, ago, clock } from "./status";
import { Banner, Btn, Tag } from "./ui";
import type { UI } from "./ui";

export function AnswerSheet({ ui, run, draft, setDraft, onClose, onSent }: { ui: UI; run: Run; draft: string; setDraft: (text: string) => void; onClose: () => void; onSent: () => void }) {
  const c = ui.theme.colors;
  const send = useRpc(answerRpc), toast = useToast();
  const [step, setStep] = useState<"edit" | "confirm">("edit");
  const [discard, setDiscard] = useState(false);
  const [full, setFull] = useState(false);
  const [problem, setProblem] = useState<{ text: string; retry: boolean } | null>(null);
  const repo = run.repo;
  const text = draft.trim();
  const mutation = useMutation({
    mutationFn: send,
    onSuccess: () => { toast.show(`Sent to ${run.id} · ${clock(new Date().toISOString())}`, { variant: "success" }); setDraft(""); onSent(); onClose(); },
    onError: (error) => {
      setStep("edit");
      setProblem(/not waiting/i.test(error.message) ? { text: "Already answered elsewhere, or the worker stopped. Nothing was sent.", retry: false } : { text: `Not sent: ${error.message}. Your draft is kept.`, retry: true });
      if (/not waiting/i.test(error.message)) onSent();
    },
  });
  const cancel = () => { if (text) { setStep("edit"); setDiscard(true); } else onClose(); };
  const confirming = step === "confirm";
  const meta = [run.agent && run.model ? `${run.agent} · ${run.model}` : run.agent || run.model || "", "needs your answer", ago(run.asked) ].filter(Boolean).join(" · ");
  return <Modal title={confirming ? (repo ? `Send to the ${repo} worker?` : "Send to the worker?") : `Answer ${run.id}`} icon={<Icon icon={ICON.chat} size={18} color={STATUS["needs-answer"].fg} />} open onOpenChange={(open) => { if (!open) cancel(); }}>
    <Modal.Content contentContainerStyle={{ padding: 16, gap: 14 }}>
      {confirming ? <>
        <Text style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{repo ? `${run.id} belongs to the ${repo} PM.` : `${run.id} is waiting for this answer.`} It will act on your answer right away.</Text>
        <View style={{ padding: 12, borderRadius: 10, backgroundColor: c.surface2 }}><Text selectable style={{ fontSize: TYPE.sm, lineHeight: 20, color: c.foreground }}>{`“${text}”`}</Text></View>
        <View style={{ flexDirection: "row", gap: 10 }}>
          <Btn ui={ui} label="Edit" onPress={() => setStep("edit")} disabled={mutation.isPending} />
          <Btn ui={ui} label={mutation.isPending ? "Sending..." : repo ? `Send to ${repo}` : "Send"} variant="primary" grow disabled={mutation.isPending} onPress={() => { setProblem(null); mutation.mutate({ id: run.id, text }); }} />
        </View>
      </> : <>
        <View style={{ flexDirection: "row", alignItems: "center", gap: 8, flexWrap: "wrap" }}>{repo && <Tag ui={ui} text={repo} />}<Text style={{ fontSize: TYPE.sm, color: c.foregroundMuted }}>{meta}</Text></View>
        <View accessibilityRole="alert" style={{ flexDirection: "row", gap: 10, padding: 12, borderRadius: 12, backgroundColor: STATUS["needs-answer"].bg }}>
          <Icon icon={ICON.info} size={18} color={STATUS["needs-answer"].fg} />
          <Text style={{ flex: 1, fontSize: TYPE.sm, lineHeight: 20, color: NOTE_TEXT }}>{repo ? <>This worker belongs to the <Text style={{ fontWeight: "700" }}>{repo}</Text> PM session.</> : "This worker belongs to another PM session."} Your answer goes straight to the worker and cannot be taken back.</Text>
        </View>
        <View style={{ gap: 6 }}>
          <Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>Question</Text>
          <View style={{ padding: 12, borderRadius: 12, backgroundColor: c.surface0 }}><Text selectable numberOfLines={full ? undefined : 5} style={{ fontSize: TYPE.md, lineHeight: 22, color: c.foreground }}>{run.question}</Text></View>
          <Pressable accessibilityRole="button" onPress={() => setFull(!full)} style={{ minHeight: 44, justifyContent: "center" }}><Text style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.accent }}>{full ? "Show less" : "Show full question"}</Text></Pressable>
        </View>
        <View style={{ gap: 6 }}>
          <Text nativeID="answer-label" style={{ fontSize: TYPE.sm, fontWeight: "600", color: c.foreground }}>Your answer</Text>
          <TextInput accessibilityLabel="Your answer" multiline blurOnSubmit={false} maxLength={2000} value={draft} onChangeText={setDraft} placeholder="Type the decision the worker should follow" placeholderTextColor={c.foregroundMuted}
            style={{ minHeight: 112, padding: 12, borderRadius: 12, borderWidth: 1.5, borderColor: c.accent, backgroundColor: c.surface1, color: c.foreground, fontSize: TYPE.md, lineHeight: 24, textAlignVertical: "top" }} />
          <Text style={{ fontSize: TYPE.sm, color: c.foregroundMuted }}>Type a decision to enable Send. You confirm once more before it goes out.</Text>
        </View>
        {problem && <Banner ui={ui} kind={problem.retry ? "danger" : "plain"} text={problem.text} action={problem.retry ? "Retry" : undefined} onAction={() => { setProblem(null); setStep("confirm"); }} />}
        {discard
          ? <View style={{ flexDirection: "row", alignItems: "center", gap: 6, paddingLeft: 14, borderRadius: 12, borderWidth: 1, borderColor: c.border }}>
            <Text style={{ flex: 1, fontSize: TYPE.sm, color: c.foreground }}>Discard your draft?</Text>
            <Btn ui={ui} label="Keep editing" variant="ghost" onPress={() => setDiscard(false)} />
            <Btn ui={ui} label="Discard" variant="ghost" tone={STATUS.failed.fg} onPress={() => { setDraft(""); onClose(); }} />
          </View>
          : <View style={{ flexDirection: "row", gap: 10 }}>
            <Btn ui={ui} label="Cancel" onPress={cancel} />
            <Btn ui={ui} label="Review and send" variant="primary" grow disabled={!text} onPress={() => { setProblem(null); setStep("confirm"); }} />
          </View>}
      </>}
    </Modal.Content>
  </Modal>;
}
