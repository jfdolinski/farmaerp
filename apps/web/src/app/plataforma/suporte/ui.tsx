"use client";

import { useRouter } from "next/navigation";
import { useCallback, useEffect, useEffectEvent, useMemo, useRef, useState } from "react";
import type { ApiError, ApiResult } from "@/lib/api";
import { ErrorNotice } from "../../error-notice";
import { changeConversation, sendText } from "./actions";
import { CallPanel, useSupportCalls } from "./call";
import { startLabel } from "./call-logic";
import { Composer } from "./composer";
import { type DeskErrors, request } from "./desk-request";
import {
  assigneeLabel, buildTimeline, checkAttachment, type Conversation, conversationMode, type ConversationStatus, groupQueue,
  lastSeq, mergeConversation, mergeMessages, type Message, type PendingMessage, previewLabel, type QueueItem, queueTimeLabel,
  textProblem, uuidv7,
} from "./support-logic";
import { Thread } from "./thread";
import look from "./support.module.css";

export type { DeskErrors };

/** Mensagem em envio, com o que é preciso para tentar de novo com o mesmo identificador. */
export interface Outgoing extends PendingMessage {
  conversationId: string;
  blob?: Blob;
  mime?: string;
  durationSeconds?: number | null;
  /** Prévia local do anexo enquanto ele sobe. */
  previewUrl?: string;
  error?: ApiError;
}

const POLL_MS = 4000;
const BASE = "/plataforma/suporte";
const GROUPS: { status: ConversationStatus; title: string; empty: string }[] = [
  { status: "waiting", title: "Aguardando", empty: "Ninguém aguardando." },
  { status: "attending", title: "Em atendimento", empty: "Nenhuma conversa em atendimento." },
  { status: "closed", title: "Encerradas", empty: "Nenhuma conversa encerrada." },
];

export function SupportDesk({ initialQueue, now: initialNow, errors }: { initialQueue: ApiResult<QueueItem[]>; now: number; errors: DeskErrors }) {
  const [queue, setQueue] = useState<QueueItem[]>(initialQueue.ok ? initialQueue.data : []);
  const [queueError, setQueueError] = useState<ApiError | null>(initialQueue.ok ? null : initialQueue.error);
  const [now, setNow] = useState(initialNow);
  const [selectedId, setSelectedId] = useState<string | null>(null);
  const [conversation, setConversation] = useState<Conversation | null>(null);
  const [conversationError, setConversationError] = useState<ApiError | null>(null);
  const [notice, setNotice] = useState<ApiError | null>(null);
  const [changing, setChanging] = useState(false);
  const [outgoing, setOutgoing] = useState<Outgoing[]>([]);
  const [drafts, setDrafts] = useState<Record<string, string>>({});
  /** Aumenta quando a conversa deve rolar para o fim (mensagem minha). */
  const [stick, setStick] = useState(0);
  /** A conversa escolhida agora, para descartar a resposta de uma consulta que já ficou para trás. */
  const selected = useRef<string | null>(null);
  const polling = useRef(false);
  const router = useRouter();

  /** Sessão expirada ou troca de senha pendente levam à tela certa. */
  const leaveIfNeeded = useCallback(
    (error: ApiError): boolean => {
      if (error.code === "FA402") {
        router.push(`/login?next=${encodeURIComponent(BASE)}&expired=1`);
        return true;
      }
      if (error.code === "FA403") {
        router.push("/trocar-senha");
        return true;
      }
      return false;
    },
    [router],
  );

  const calls = useSupportCalls(errors, leaveIfNeeded);

  const refreshQueue = useCallback(async () => {
    const result = await request<QueueItem[]>(`${BASE}/fila`, errors);
    setNow(Date.now());
    if (!result.ok) {
      if (!leaveIfNeeded(result.error)) setQueueError(result.error);
      return;
    }
    setQueueError(null);
    // Sem novidade, a lista fica como está (não redesenha).
    setQueue((current) => (JSON.stringify(current) === JSON.stringify(result.data) ? current : result.data));
  }, [errors, leaveIfNeeded]);

  /** Busca a conversa: inteira ao abrir, ou só o que veio depois do que a tela já tem. */
  const refreshConversation = useCallback(
    async (id: string, after: number | null) => {
      const query = new URLSearchParams();
      if (after !== null) query.set("after", String(after));
      // Só marca como lida com a aba à vista de quem atende.
      if (document.visibilityState === "visible") query.set("read", "1");
      const result = await request<Conversation>(`${BASE}/conversa/${id}?${query}`, errors);
      if (selected.current !== id) return;
      if (!result.ok) {
        if (!leaveIfNeeded(result.error)) setConversationError(result.error);
        return;
      }
      setConversationError(null);
      setConversation((current) =>
        after !== null && current?.id === id ? mergeConversation(current, result.data) : result.data,
      );
    },
    [errors, leaveIfNeeded],
  );

  const poll = useEffectEvent(async () => {
    if (document.visibilityState !== "visible" || polling.current) return;
    polling.current = true;
    try {
      const open = conversation && conversation.id === selectedId ? conversation : null;
      await Promise.all([
        refreshQueue(),
        // A conversa que ainda não abriu (falhou ao carregar) é pedida inteira de novo.
        selectedId ? refreshConversation(selectedId, open ? lastSeq(open.messages) : null) : null,
      ]);
    } finally {
      polling.current = false;
    }
  });

  useEffect(() => {
    const timer = window.setInterval(() => void poll(), POLL_MS);
    const onVisible = () => void poll();
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      window.clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, []);

  const waitingCount = queue.filter((item) => item.status === "waiting").length;
  useEffect(() => {
    // Quem está em outra aba vê na aba do navegador que tem gente esperando.
    document.title = waitingCount > 0 ? `(${waitingCount}) Suporte · Suri` : "Suporte · Suri";
  }, [waitingCount]);

  function openConversation(id: string) {
    if (id === selectedId) return;
    selected.current = id;
    setSelectedId(id);
    setConversation(null);
    setConversationError(null);
    setNotice(null);
    // A fila vem em seguida: o selo de não lidas some assim que a conversa abre.
    void refreshConversation(id, null).then(refreshQueue);
  }

  function closeConversation() {
    selected.current = null;
    setSelectedId(null);
    setConversation(null);
    setConversationError(null);
    setNotice(null);
  }

  async function change(action: "take" | "release" | "close") {
    if (!conversation || changing) return;
    if (action === "close" && !window.confirm(`Encerrar a conversa com ${conversation.userName}? Se a pessoa escrever de novo, a conversa volta para a fila.`)) {
      return;
    }
    const id = conversation.id;
    setChanging(true);
    setNotice(null);
    let result: ApiResult<{ status: string }>;
    try {
      result = await changeConversation(id, action);
    } catch {
      result = { ok: false, error: errors.FA001 };
    }
    setChanging(false);
    if (!result.ok && !leaveIfNeeded(result.error)) setNotice(result.error);
    // Deu certo ou não (outro atendente pegou antes), a tela mostra como ficou.
    await Promise.all([refreshQueue(), refreshConversation(id, lastSeq(conversation.messages))]);
  }

  const patchOutgoing = (id: string, patch: Partial<Outgoing>) =>
    setOutgoing((items) => items.map((item) => (item.id === id ? { ...item, ...patch } : item)));

  const dropOutgoing = useCallback((item: Outgoing) => {
    if (item.previewUrl) URL.revokeObjectURL(item.previewUrl);
    setOutgoing((items) => items.filter((other) => other.id !== item.id));
  }, []);

  /** Envia (ou reenvia, com o mesmo identificador: a central não duplica). */
  const deliver = useCallback(
    async (item: Outgoing) => {
      let result: ApiResult<Message>;
      if (item.kind === "text") {
        try {
          result = await sendText(item.conversationId, item.id, item.body);
        } catch {
          result = { ok: false, error: errors.FA001 };
        }
      } else {
        const query = new URLSearchParams({ kind: item.kind });
        if (item.durationSeconds != null) query.set("duration", String(item.durationSeconds));
        result = await request<Message>(`${BASE}/envio/${item.conversationId}/${item.id}?${query}`, errors, {
          method: "PUT",
          headers: { "Content-Type": item.mime ?? "" },
          body: item.blob,
        });
      }
      if (!result.ok) {
        if (!leaveIfNeeded(result.error)) patchOutgoing(item.id, { state: "failed", error: result.error });
        return;
      }
      const message = result.data;
      setConversation((current) =>
        current?.id === item.conversationId ? { ...current, messages: mergeMessages(current.messages, [message]) } : current,
      );
      dropOutgoing(item);
    },
    [errors, dropOutgoing, leaveIfNeeded],
  );

  function enqueue(item: Outgoing) {
    setNotice(null);
    setOutgoing((items) => [...items, item]);
    setStick((value) => value + 1);
    void deliver(item);
  }

  function submitText() {
    if (!conversation) return;
    const body = (drafts[conversation.id] ?? "").trim();
    if (body === "") return;
    if (textProblem(body)) {
      setNotice(errors.FA593);
      return;
    }
    setDrafts((current) => ({ ...current, [conversation.id]: "" }));
    enqueue({ id: uuidv7(), conversationId: conversation.id, kind: "text", body, createdAt: new Date().toISOString(), state: "sending" });
  }

  function submitFile(blob: Blob, durationSeconds: number | null) {
    if (!conversation) return;
    // As mesmas regras do banco, ditas antes de o arquivo subir.
    const check = checkAttachment({ mime: blob.type, size: blob.size, durationSeconds });
    if (!check.ok) {
      setNotice(errors[check.code]);
      return;
    }
    enqueue({
      id: uuidv7(),
      conversationId: conversation.id,
      kind: check.kind,
      body: "",
      createdAt: new Date().toISOString(),
      state: "sending",
      blob,
      mime: check.mime,
      durationSeconds: check.kind === "audio" && durationSeconds != null ? Math.max(1, Math.round(durationSeconds)) : null,
      previewUrl: URL.createObjectURL(blob),
    });
  }

  const retry = useCallback(
    (item: Outgoing) => {
      patchOutgoing(item.id, { state: "sending", error: undefined });
      void deliver(item);
    },
    [deliver],
  );

  const groups = useMemo(() => groupQueue(queue), [queue]);
  const pending = useMemo(() => outgoing.filter((item) => item.conversationId === selectedId), [outgoing, selectedId]);
  const entries = useMemo(
    () => (conversation ? buildTimeline(conversation.messages, conversation.events, pending) : []),
    [conversation, pending],
  );
  const mode = conversation ? conversationMode(conversation) : null;
  // Enquanto a conversa abre, o cabeçalho já mostra quem é, pela fila.
  const heading = conversation ?? queue.find((item) => item.id === selectedId) ?? null;

  return (
    <>
    <CallPanel calls={calls} />
    <div className={look.desk} data-view={selectedId ? "chat" : "list"}>
      <nav className={look.queue} aria-label="Fila do suporte">
        {queueError && <ErrorNotice error={queueError} />}
        {GROUPS.map((group) => (
          <section key={group.status} className={look.group} aria-labelledby={`fila-${group.status}`}>
            <h2 id={`fila-${group.status}`}>
              {group.title}
              <span className={look.count} data-attention={group.status === "waiting" && groups.waiting.length > 0 ? "" : undefined}>
                {groups[group.status].length}
              </span>
            </h2>
            {groups[group.status].length === 0 ? (
              <p className={look.empty}>{group.empty}</p>
            ) : (
              <ul>
                {groups[group.status].map((item) => (
                  <QueueRow key={item.id} item={item} now={now} current={item.id === selectedId} onOpen={openConversation} />
                ))}
              </ul>
            )}
          </section>
        ))}
      </nav>

      <section className={look.chat} aria-label="Conversa">
        {!selectedId && <p className={look.placeholder}>Escolha uma conversa da fila para ver as mensagens.</p>}
        {selectedId && (
          <>
            <header className={look.chatHeader}>
              <button type="button" className={look.back} onClick={closeConversation}>
                ← Fila
              </button>
              <div className={look.who}>
                <h2>{heading?.userName ?? "Conversa"}</h2>
                {heading && (
                  <p>
                    {heading.groupName}
                    {heading.branches.length > 0 && ` · ${heading.branches.join(", ")}`}
                  </p>
                )}
              </div>
              {conversation && (
                <div className={look.headerActions}>
                  {mode === "take" && (
                    <button type="submit" onClick={() => void change("take")} disabled={changing}>
                      Atender
                    </button>
                  )}
                  {mode === "mine" && (
                    <>
                      {/* Só quem está com a conversa liga; com uma chamada na tela, não dá para começar outra. */}
                      <button
                        type="button"
                        onClick={() => calls.start(conversation.id, "audio")}
                        disabled={calls.busy}
                        aria-label={startLabel("audio", conversation.userName)}
                        title="Chamada de áudio"
                      >
                        <span aria-hidden="true">📞</span> Ligar
                      </button>
                      <button
                        type="button"
                        onClick={() => calls.start(conversation.id, "video")}
                        disabled={calls.busy}
                        aria-label={startLabel("video", conversation.userName)}
                        title="Chamada de vídeo"
                      >
                        <span aria-hidden="true">🎥</span> Vídeo
                      </button>
                      <button type="button" onClick={() => void change("release")} disabled={changing}>
                        Devolver à fila
                      </button>
                      <button type="button" onClick={() => void change("close")} disabled={changing}>
                        Encerrar
                      </button>
                    </>
                  )}
                </div>
              )}
            </header>
            {conversation && mode === "other" && (
              <p className={look.readOnly} role="status">
                {conversation.assignedName ?? "Outro atendente"} está atendendo esta conversa. Você pode ler, mas não responder.
              </p>
            )}
            {conversation && conversation.status === "closed" && (
              <p className={look.readOnly} role="status">
                Conversa encerrada. Use Atender para reabrir e responder.
              </p>
            )}
            {conversationError && <ErrorNotice error={conversationError} />}
            {!conversation && !conversationError && <p className={look.placeholder}>Carregando a conversa...</p>}
            {conversation && (
              <>
                <Thread
                  key={conversation.id}
                  entries={entries}
                  marks={conversation}
                  now={now}
                  stick={stick}
                  onRetry={retry}
                  onDiscard={dropOutgoing}
                />
                {notice && (
                  <div className={look.notice}>
                    <ErrorNotice error={notice} />
                    <button type="button" onClick={() => setNotice(null)}>
                      Fechar aviso
                    </button>
                  </div>
                )}
                <Composer
                  key={`composer-${conversation.id}`}
                  onMicProblem={() => setNotice(errors.FA239)}
                  enabled={mode === "mine"}
                  hint={
                    mode === "take"
                      ? "Clique em Atender para responder a esta conversa."
                      : mode === "other"
                        ? `${conversation.assignedName ?? "Outro atendente"} está respondendo esta conversa.`
                        : null
                  }
                  text={drafts[conversation.id] ?? ""}
                  onText={(text) => setDrafts((current) => ({ ...current, [conversation.id]: text }))}
                  onSendText={submitText}
                  onSendFile={submitFile}
                />
              </>
            )}
          </>
        )}
      </section>
    </div>
    </>
  );
}

function QueueRow({ item, now, current, onOpen }: { item: QueueItem; now: number; current: boolean; onOpen: (id: string) => void }) {
  const assignee = assigneeLabel(item);
  return (
    <li>
      <button type="button" className={look.row} aria-current={current ? "true" : undefined} onClick={() => onOpen(item.id)}>
        <span className={look.rowTop}>
          <strong>{item.userName}</strong>
          {item.unread > 0 && (
            <span className={look.unread} aria-label={item.unread === 1 ? "1 mensagem não lida" : `${item.unread} mensagens não lidas`}>
              {item.unread > 99 ? "99+" : item.unread}
            </span>
          )}
        </span>
        <span className={look.rowPlace}>
          {item.groupName}
          {item.branches.length > 0 && ` · ${item.branches.join(", ")}`}
        </span>
        <span className={look.rowPreview}>{previewLabel(item.preview)}</span>
        <span className={look.rowMeta}>
          <span>{queueTimeLabel(item, now)}</span>
          {assignee && <span>{assignee}</span>}
        </span>
      </button>
    </li>
  );
}
