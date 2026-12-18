"use client";

import { type KeyboardEvent, useEffect, useRef, useState } from "react";
import { ATTACHMENT_ACCEPT, baseMime, durationLabel, MAX_AUDIO_SECONDS, MAX_TEXT } from "./support-logic";
import look from "./support.module.css";

const EMOJIS = ["😀", "😊", "😉", "😂", "🙂", "🙏", "👍", "👏", "👌", "💪", "✅", "❌", "⚠️", "⏳", "🔎", "📎", "📷", "💊", "🧾", "💳", "🖨️", "💻", "📱", "❤️"];
/** Formatos de gravação, do preferido ao aceito pelo Safari; todos estão na lista do suporte. */
const RECORD_TYPES = ["audio/webm;codecs=opus", "audio/webm", "audio/mp4", "audio/ogg;codecs=opus"];

interface Recording {
  recorder: MediaRecorder;
  stream: MediaStream;
  chunks: Blob[];
  startedAt: number;
  timer: number;
  cancelled: boolean;
}

/** Duração de um arquivo de áudio, lida pelo navegador (nulo quando ele não consegue dizer). */
function audioSeconds(file: Blob): Promise<number | null> {
  return new Promise((resolve) => {
    const url = URL.createObjectURL(file);
    const audio = new Audio();
    const finish = (value: number | null) => {
      window.clearTimeout(timeout);
      URL.revokeObjectURL(url);
      resolve(value);
    };
    const timeout = window.setTimeout(() => finish(null), 4000);
    audio.preload = "metadata";
    audio.onloadedmetadata = () => finish(Number.isFinite(audio.duration) ? audio.duration : null);
    audio.onerror = () => finish(null);
    audio.src = url;
  });
}

interface ComposerProps {
  /** Só quem está com a conversa responde. */
  enabled: boolean;
  /** Por que a resposta está travada. */
  hint: string | null;
  text: string;
  onText: (text: string) => void;
  onSendText: () => void;
  onSendFile: (file: Blob, durationSeconds: number | null) => void;
  /** O navegador não liberou o microfone (ou não grava áudio): a tela mostra o erro do catálogo. */
  onMicProblem: () => void;
}

/** Caixa de resposta: texto (Enter envia, Shift+Enter quebra a linha), emojis, anexo e áudio pelo microfone. */
export function Composer({ enabled, hint, text, onText, onSendText, onSendFile, onMicProblem }: ComposerProps) {
  const area = useRef<HTMLTextAreaElement>(null);
  const picker = useRef<HTMLInputElement>(null);
  const recording = useRef<Recording | null>(null);
  const [emojis, setEmojis] = useState(false);
  const [seconds, setSeconds] = useState<number | null>(null);
  const length = [...text].length;

  useEffect(
    () => () => {
      // Saiu da conversa no meio da gravação: o microfone é solto e nada é enviado.
      const session = recording.current;
      if (!session) return;
      session.cancelled = true;
      if (session.recorder.state !== "inactive") session.recorder.stop();
    },
    [],
  );

  useEffect(() => {
    // A conversa deixou de estar comigo no meio da gravação: para e não envia.
    const session = recording.current;
    if (enabled || !session) return;
    session.cancelled = true;
    if (session.recorder.state !== "inactive") session.recorder.stop();
  }, [enabled]);

  function onKeyDown(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (event.key === "Enter" && !event.shiftKey && !event.nativeEvent.isComposing) {
      event.preventDefault();
      onSendText();
    }
    if (event.key === "Escape") setEmojis(false);
  }

  function insertEmoji(emoji: string) {
    const element = area.current;
    const start = element?.selectionStart ?? text.length;
    const end = element?.selectionEnd ?? text.length;
    onText(text.slice(0, start) + emoji + text.slice(end));
    // O cursor volta para logo depois do emoji, já com o texto novo na caixa.
    requestAnimationFrame(() => {
      element?.focus();
      element?.setSelectionRange(start + emoji.length, start + emoji.length);
    });
  }

  async function onPick(file: File | undefined) {
    if (picker.current) picker.current.value = "";
    if (!file) return;
    const duration = baseMime(file.type).startsWith("audio/") ? await audioSeconds(file) : null;
    onSendFile(file, duration);
  }

  async function startRecording() {
    setEmojis(false);
    if (!navigator.mediaDevices?.getUserMedia || typeof MediaRecorder === "undefined") {
      onMicProblem();
      return;
    }
    let stream: MediaStream;
    try {
      stream = await navigator.mediaDevices.getUserMedia({ audio: true });
    } catch {
      onMicProblem();
      return;
    }
    const type = RECORD_TYPES.find((candidate) => MediaRecorder.isTypeSupported(candidate));
    let recorder: MediaRecorder;
    try {
      // 64 kbps: cinco minutos ficam bem abaixo dos 10 MB.
      recorder = new MediaRecorder(stream, { ...(type ? { mimeType: type } : {}), audioBitsPerSecond: 64_000 });
    } catch {
      stream.getTracks().forEach((track) => track.stop());
      onMicProblem();
      return;
    }
    const session: Recording = { recorder, stream, chunks: [], startedAt: performance.now(), timer: 0, cancelled: false };
    recorder.ondataavailable = (event) => {
      if (event.data.size > 0) session.chunks.push(event.data);
    };
    recorder.onstop = () => {
      window.clearInterval(session.timer);
      stream.getTracks().forEach((track) => track.stop());
      if (recording.current === session) recording.current = null;
      setSeconds(null);
      if (session.cancelled || session.chunks.length === 0) return;
      const elapsed = Math.round((performance.now() - session.startedAt) / 1000);
      const blob = new Blob(session.chunks, { type: baseMime(recorder.mimeType || type || "audio/webm") });
      onSendFile(blob, Math.min(MAX_AUDIO_SECONDS, Math.max(1, elapsed)));
    };
    session.timer = window.setInterval(() => {
      const elapsed = Math.floor((performance.now() - session.startedAt) / 1000);
      setSeconds(Math.min(MAX_AUDIO_SECONDS, elapsed));
      // Cinco minutos: para sozinho e envia.
      if (elapsed >= MAX_AUDIO_SECONDS && recorder.state !== "inactive") recorder.stop();
    }, 250);
    recording.current = session;
    setSeconds(0);
    recorder.start(1000);
  }

  function stopRecording(send: boolean) {
    const session = recording.current;
    if (!session) return;
    session.cancelled = !send;
    if (session.recorder.state !== "inactive") session.recorder.stop();
  }

  if (!enabled) {
    return (
      <div className={look.composer}>
        <p className={look.locked}>{hint}</p>
      </div>
    );
  }

  if (seconds !== null) {
    return (
      <div className={look.composer}>
        <div className={look.recording}>
          <span role="timer" aria-label="Tempo de gravação">
            <span className={look.dot} aria-hidden="true" /> Gravando {durationLabel(seconds)} de {durationLabel(MAX_AUDIO_SECONDS)}
          </span>
          <button type="button" onClick={() => stopRecording(false)}>
            Cancelar
          </button>
          <button type="submit" onClick={() => stopRecording(true)}>
            Parar e enviar
          </button>
        </div>
      </div>
    );
  }

  return (
    <form
      className={look.composer}
      onSubmit={(event) => {
        event.preventDefault();
        setEmojis(false);
        onSendText();
      }}
    >
      {emojis && (
        <div className={look.emojis} role="group" aria-label="Emojis frequentes">
          {EMOJIS.map((emoji) => (
            <button key={emoji} type="button" onClick={() => insertEmoji(emoji)} aria-label={`Inserir ${emoji}`}>
              {emoji}
            </button>
          ))}
        </div>
      )}
      <label className={look.field}>
        <span className={look.srOnly}>Resposta (Enter envia, Shift+Enter quebra a linha)</span>
        <textarea
          data-keep-case
          ref={area}
          rows={2}
          value={text}
          onChange={(event) => onText(event.target.value)}
          onKeyDown={onKeyDown}
          placeholder="Escreva a resposta. Enter envia; Shift+Enter quebra a linha."
          aria-invalid={length > MAX_TEXT}
        />
      </label>
      <div className={look.tools}>
        <button type="button" onClick={() => setEmojis((open) => !open)} aria-expanded={emojis} title="Emojis">
          <span aria-hidden="true">🙂</span> Emoji
        </button>
        <button type="button" onClick={() => picker.current?.click()} title="Imagem, áudio ou vídeo">
          <span aria-hidden="true">📎</span> Anexar
        </button>
        <button type="button" onClick={() => void startRecording()} title="Gravar áudio pelo microfone (até 5 minutos)">
          <span aria-hidden="true">🎤</span> Gravar áudio
        </button>
        <input
          ref={picker}
          type="file"
          accept={ATTACHMENT_ACCEPT}
          hidden
          onChange={(event) => void onPick(event.target.files?.[0])}
          aria-label="Anexar imagem, áudio ou vídeo"
        />
        {length > MAX_TEXT - 200 && (
          <small className={length > MAX_TEXT ? look.over : undefined} aria-live="polite">
            {length.toLocaleString("pt-BR")} de {MAX_TEXT.toLocaleString("pt-BR")} caracteres
          </small>
        )}
        <button type="submit" className={look.send} disabled={text.trim() === ""}>
          Enviar
        </button>
      </div>
    </form>
  );
}
