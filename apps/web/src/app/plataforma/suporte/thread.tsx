"use client";

import { memo, useLayoutEffect, useRef, useState } from "react";
import { formatReference } from "../../error-notice";
import {
  durationLabel, eventLabel, KIND_LABEL, type Message, messageStatus, STATUS_LABEL, timeLabel, type TimelineEntry,
} from "./support-logic";
import type { Outgoing } from "./ui";
import look from "./support.module.css";

const EXPIRED = "Anexo expirado (os anexos ficam guardados por 10 dias)";
const fileUrl = (id: string) => `/plataforma/suporte/arquivo/${id}`;

interface ThreadProps {
  entries: TimelineEntry[];
  marks: { userReceivedSeq: number; userReadSeq: number };
  now: number;
  /** Muda quando a conversa deve rolar para o fim (mensagem minha). */
  stick: number;
  onRetry: (item: Outgoing) => void;
  onDiscard: (item: Outgoing) => void;
}

/**
 * As mensagens e os eventos da conversa. Só rola para o fim sozinha quando já estava no fim ou quando
 * a mensagem é de quem atende; se não, avisa que chegou mensagem nova.
 */
export const Thread = memo(function Thread({ entries, marks, now, stick, onRetry, onDiscard }: ThreadProps) {
  const scroller = useRef<HTMLDivElement>(null);
  const zoom = useRef<HTMLDialogElement>(null);
  const atBottom = useRef(true);
  const lastStick = useRef<number | null>(null);
  const lastKey = entries.at(-1)?.key ?? "";
  const [bottom, setBottom] = useState(true);
  const [seenKey, setSeenKey] = useState(lastKey);
  const [zoomed, setZoomed] = useState<string | null>(null);

  useLayoutEffect(() => {
    const element = scroller.current;
    if (!element) return;
    const forced = lastStick.current !== stick;
    lastStick.current = stick;
    if (forced || atBottom.current) element.scrollTop = element.scrollHeight;
  }, [lastKey, entries.length, stick]);

  function onScroll() {
    const element = scroller.current;
    if (!element) return;
    const near = element.scrollHeight - element.scrollTop - element.clientHeight < 48;
    atBottom.current = near;
    setBottom(near);
    if (near) setSeenKey(lastKey);
  }

  function toEnd() {
    const element = scroller.current;
    if (element) element.scrollTop = element.scrollHeight;
  }

  function openImage(id: string) {
    setZoomed(id);
    zoom.current?.showModal();
  }

  return (
    <div className={look.threadWrap}>
      <div className={look.thread} ref={scroller} onScroll={onScroll} role="log" aria-label="Mensagens da conversa" tabIndex={0}>
        {entries.length === 0 && <p className={look.placeholder}>Nenhuma mensagem nesta conversa.</p>}
        {entries.map((entry) => {
          if (entry.type === "event") {
            return (
              <p key={entry.key} className={look.event}>
                {eventLabel(entry.event)} · {timeLabel(entry.event.at, now)}
              </p>
            );
          }
          if (entry.type === "pending") {
            return <PendingBubble key={entry.key} item={entry.pending as Outgoing} onRetry={onRetry} onDiscard={onDiscard} />;
          }
          const { message } = entry;
          return (
            <article key={entry.key} className={look.bubble} data-side={message.fromSupport ? "support" : "person"}>
              <header>
                <strong>{message.authorName}</strong>
                <time dateTime={message.sentAt}>{timeLabel(message.sentAt, now)}</time>
              </header>
              {message.kind === "text" ? <p className={look.text}>{message.body}</p> : <Attachment message={message} onZoom={openImage} />}
              {message.fromSupport && <footer>{STATUS_LABEL[messageStatus(message.seq, marks)]}</footer>}
            </article>
          );
        })}
      </div>
      {!bottom && seenKey !== lastKey && (
        <button type="button" className={look.newBelow} onClick={toEnd}>
          Mensagens novas ↓
        </button>
      )}
      <dialog ref={zoom} className={look.zoom} onClose={() => setZoomed(null)} aria-label="Imagem ampliada">
        {zoomed && (
          // eslint-disable-next-line @next/next/no-img-element -- anexo da conversa, repassado com a sessão
          <img src={fileUrl(zoomed)} alt="Imagem enviada na conversa, ampliada" />
        )}
        <form method="dialog">
          <button type="submit">Fechar</button>
        </form>
      </dialog>
    </div>
  );
});

/** Imagem (miniatura que abre maior), áudio ou vídeo; o que já saiu da guarda aparece como expirado. */
function Attachment({ message, onZoom }: { message: Message; onZoom: (id: string) => void }) {
  const [missing, setMissing] = useState(false);
  if (message.file?.expired || missing) return <p className={look.expired}>{EXPIRED}</p>;
  const url = fileUrl(message.id);
  if (message.kind === "image") {
    return (
      <button type="button" className={look.thumb} onClick={() => onZoom(message.id)} aria-label="Abrir a imagem maior">
        {/* eslint-disable-next-line @next/next/no-img-element -- anexo da conversa, repassado com a sessão */}
        <img src={url} alt={`Imagem enviada por ${message.authorName}`} loading="lazy" onError={() => setMissing(true)} />
      </button>
    );
  }
  if (message.kind === "audio") {
    return (
      <div className={look.media}>
        <audio controls preload="none" src={url} aria-label={`Áudio enviado por ${message.authorName}`} onError={() => setMissing(true)} />
        {message.file?.durationSeconds != null && <small>Áudio de {durationLabel(message.file.durationSeconds)}</small>}
      </div>
    );
  }
  return (
    <video
      className={look.video}
      controls
      preload="metadata"
      src={url}
      aria-label={`Vídeo enviado por ${message.authorName}`}
      onError={() => setMissing(true)}
    />
  );
}

/** Mensagem que ainda está indo, ou que falhou e espera a pessoa tentar de novo. */
function PendingBubble({ item, onRetry, onDiscard }: { item: Outgoing; onRetry: (item: Outgoing) => void; onDiscard: (item: Outgoing) => void }) {
  return (
    <article className={look.bubble} data-side="support" data-state={item.state}>
      {item.kind === "text" && <p className={look.text}>{item.body}</p>}
      {item.kind === "image" && item.previewUrl && (
        <span className={look.thumb}>
          {/* eslint-disable-next-line @next/next/no-img-element -- prévia local do arquivo escolhido */}
          <img src={item.previewUrl} alt="Imagem que está sendo enviada" />
        </span>
      )}
      {item.kind === "audio" && item.previewUrl && (
        <div className={look.media}>
          <audio controls preload="metadata" src={item.previewUrl} aria-label="Áudio que está sendo enviado" />
        </div>
      )}
      {item.kind === "video" && <p className={look.text}>{KIND_LABEL.video}</p>}
      {item.state === "sending" ? (
        <footer role="status">Enviando...</footer>
      ) : (
        <div className={look.failed} role="alert">
          <strong>Não enviada. {item.error?.message}</strong>
          {item.error && <span>{item.error.action}</span>}
          {item.error && <small>{formatReference(item.error.code, item.error.traceId)}</small>}
          <span className={look.failedActions}>
            <button type="button" onClick={() => onRetry(item)}>
              Tentar de novo
            </button>
            <button type="button" onClick={() => onDiscard(item)}>
              Descartar
            </button>
          </span>
        </div>
      )}
    </article>
  );
}
