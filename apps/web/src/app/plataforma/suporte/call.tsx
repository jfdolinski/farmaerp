"use client";

import { useEffect, useEffectEvent, useRef, useState } from "react";
import type { ApiError, ApiResult } from "@/lib/api";
import { ErrorNotice } from "../../error-notice";
import { answerCall, endCall, sendCallSignal, startCall } from "./actions";
import {
  type Call, CALL_POLL_MS, type CallKind, callerName, callPhase, callSeconds, type CallSetup, type CallStep, type CallUpdate,
  CONNECT_TIMEOUT_MS, CURRENT_EVERY, currentCallAction, encodeCandidate, type IceServer, incomingLabel, kindLabel,
  mediaConstraints, type Negotiation, newNegotiation, onCallUpdate, pollFailure, signalFits, type SignalKind, statusLabel,
} from "./call-logic";
import { type DeskErrors, request } from "./desk-request";
import { durationLabel, uuidv7 } from "./support-logic";
import look from "./support.module.css";

const BASE = "/plataforma/suporte";

/** O que o painel mostra da chamada desta tela. */
interface CallView {
  call: Call;
  /** Quando a conexão fechou (nulo: ainda não). */
  connectedAt: number | null;
  muted: boolean;
  cameraOff: boolean;
  local: MediaStream | null;
  remote: MediaStream | null;
  /** O atendente clicou em Atender e o navegador ainda está liberando o microfone. */
  answering: boolean;
}

/** A chamada desta tela, com o que não é desenhado: conexão, microfone/câmera e filas de trabalho. */
interface Session {
  call: Call;
  negotiation: Negotiation;
  iceServers: IceServer[] | null;
  stream: MediaStream | null;
  peer: RTCPeerConnection | null;
  remoteTracks: MediaStreamTrack[];
  connected: boolean;
  /** Passos da conexão, um de cada vez. */
  work: Promise<void>;
  /** Recados para o outro lado, na ordem em que nasceram. */
  outbox: Promise<void>;
  polling: boolean;
  failingSince: number | null;
  answering: boolean;
  connectTimer: number;
  closed: boolean;
}

function newSession(call: Call, iceServers: IceServer[] | null, stream: MediaStream | null): Session {
  return {
    call, negotiation: newNegotiation(), iceServers, stream, peer: null, remoteTracks: [], connected: false,
    work: Promise.resolve(), outbox: Promise.resolve(), polling: false, failingSince: null, answering: false,
    connectTimer: 0, closed: false,
  };
}

function stopTracks(stream: MediaStream | null) {
  stream?.getTracks().forEach((track) => track.stop());
}

/** Solta microfone, câmera e conexão. */
function release(session: Session) {
  session.closed = true;
  window.clearTimeout(session.connectTimer);
  stopTracks(session.stream);
  const peer = session.peer;
  if (!peer) return;
  peer.onicecandidate = null;
  peer.ontrack = null;
  peer.onconnectionstatechange = null;
  try {
    peer.close();
  } catch {
    // Já fechada.
  }
}

/** Pede microfone (e câmera, no vídeo); nulo quando o navegador não libera ou não faz chamadas. */
async function openMedia(kind: CallKind): Promise<MediaStream | null> {
  if (!navigator.mediaDevices?.getUserMedia || typeof RTCPeerConnection === "undefined") return null;
  try {
    return await navigator.mediaDevices.getUserMedia(mediaConstraints(kind));
  } catch {
    return null;
  }
}

/** Erro inesperado da ação do servidor (rede) vira erro do catálogo. */
async function act<T>(action: Promise<ApiResult<T>>, fallback: ApiError): Promise<ApiResult<T>> {
  try {
    return await action;
  } catch {
    return { ok: false, error: fallback };
  }
}

export interface SupportCalls {
  /** Há chamada nesta tela, em outra janela, ou começando: não dá para ligar agora. */
  busy: boolean;
  start: (conversationId: string, kind: CallKind) => void;
  view: CallView | null;
  elsewhere: Call | null;
  problem: ApiError | null;
  notice: string | null;
  now: number;
  answer: () => void;
  decline: () => void;
  hangUp: () => void;
  endElsewhere: () => void;
  toggleMute: () => void;
  toggleCamera: () => void;
  closeProblem: () => void;
  closeNotice: () => void;
}

/**
 * Chamadas de áudio e vídeo do atendente. A central só guarda a situação e passa os recados de conexão
 * de um lado para o outro; o áudio e o vídeo vão direto entre o navegador e o aparelho da pessoa.
 * As decisões ficam em call-logic; aqui só a cola com o navegador.
 */
export function useSupportCalls(errors: DeskErrors, leaveIfNeeded: (error: ApiError) => boolean): SupportCalls {
  const [view, setView] = useState<CallView | null>(null);
  const [elsewhere, setElsewhere] = useState<Call | null>(null);
  const [problem, setProblem] = useState<ApiError | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [starting, setStarting] = useState(false);
  const [now, setNow] = useState(0);
  const current = useRef<Session | null>(null);
  const startingNow = useRef(false);
  const checking = useRef(false);
  const ticks = useRef(0);
  const gone = useRef(false);
  /** Chamadas que esta tela acabou de fechar: uma consulta antiga não as traz de volta. */
  const dismissed = useRef<string[]>([]);

  const dismiss = (id: string) => {
    dismissed.current = [...dismissed.current.slice(-9), id];
  };

  const patch = (session: Session, change: Partial<CallView>) => {
    if (current.current === session) setView((value) => (value ? { ...value, ...change } : value));
  };

  function adopt(session: Session) {
    current.current = session;
    setElsewhere(null);
    setNotice(null);
    setView({ call: session.call, connectedAt: null, muted: false, cameraOff: false, local: session.stream, remote: null, answering: false });
  }

  /** Fecha a chamada desta tela: solta tudo, some com o painel e deixa o aviso (ou o erro). */
  function finish(session: Session, text: string | null, error?: ApiError) {
    if (session.closed) return;
    release(session);
    dismiss(session.call.id);
    if (current.current === session) {
      current.current = null;
      setView(null);
    }
    if (gone.current) return;
    setNotice(text);
    if (error) setProblem(error);
  }

  /** A conexão não fechou (ou caiu): encerra na central e mostra o erro do catálogo. */
  function lost(session: Session) {
    if (session.closed) return;
    finish(session, null, errors.FA252);
    void act(endCall(session.call.id), errors.FA001);
  }

  function send(session: Session, kind: SignalKind, payload: string) {
    if (!signalFits(payload)) {
      // Sem a oferta ou a resposta a chamada não conecta; um caminho de rede a menos não impede.
      if (kind !== "candidate") lost(session);
      return;
    }
    session.outbox = session.outbox.then(async () => {
      if (session.closed) return;
      const result = await act(sendCallSignal(session.call.id, kind, payload), errors.FA001);
      if (result.ok || session.closed || leaveIfNeeded(result.error)) return;
      // Chamada já encerrada (FA248): a consulta seguinte fecha o painel com o aviso certo.
      if (kind !== "candidate" && result.error.code !== "FA248") lost(session);
    });
  }

  function connect(session: Session): RTCPeerConnection {
    if (session.peer) return session.peer;
    const peer = new RTCPeerConnection({ iceServers: session.iceServers ?? [] });
    session.peer = peer;
    const stream = session.stream;
    stream?.getTracks().forEach((track) => peer.addTrack(track, stream));
    peer.onicecandidate = (event) => {
      const payload = event.candidate ? encodeCandidate(event.candidate) : null;
      if (payload) send(session, "candidate", payload);
    };
    peer.ontrack = (event) => {
      if (session.closed || session.remoteTracks.includes(event.track)) return;
      session.remoteTracks = [...session.remoteTracks, event.track];
      patch(session, { remote: new MediaStream(session.remoteTracks) });
    };
    peer.onconnectionstatechange = () => {
      if (session.closed) return;
      if (peer.connectionState === "connected" && !session.connected) {
        session.connected = true;
        window.clearTimeout(session.connectTimer);
        const at = Date.now();
        setNow(at);
        patch(session, { connectedAt: at });
      }
      if (peer.connectionState === "failed") lost(session);
    };
    return peer;
  }

  async function runStep(session: Session, step: CallStep) {
    if (session.closed) return;
    if (step.type === "watch") {
      session.connectTimer = window.setTimeout(() => {
        if (!session.connected) lost(session);
      }, CONNECT_TIMEOUT_MS);
      return;
    }
    if (step.type === "candidate") {
      try {
        await session.peer?.addIceCandidate(step.candidate);
      } catch {
        // Um caminho de rede recusado não derruba a chamada: os outros servem.
      }
      return;
    }
    if (step.type === "offer") {
      const peer = connect(session);
      const offer = await peer.createOffer();
      if (session.closed) return;
      await peer.setLocalDescription(offer);
      send(session, "offer", offer.sdp ?? "");
      return;
    }
    if (step.type === "answer") {
      const peer = connect(session);
      await peer.setRemoteDescription({ type: "offer", sdp: step.sdp });
      if (session.closed) return;
      const answer = await peer.createAnswer();
      if (session.closed) return;
      await peer.setLocalDescription(answer);
      send(session, "answer", answer.sdp ?? "");
      return;
    }
    if (step.type === "remote") await connect(session).setRemoteDescription({ type: "answer", sdp: step.sdp });
  }

  async function pollCall(session: Session) {
    if (session.polling || session.closed) return;
    session.polling = true;
    const result = await request<CallUpdate>(`${BASE}/chamada/${session.call.id}?after=${session.negotiation.lastSeq}`, errors);
    session.polling = false;
    if (session.closed) return;
    if (!result.ok) {
      if (leaveIfNeeded(result.error)) return;
      session.failingSince ??= Date.now();
      const decision = pollFailure(result.error, Date.now() - session.failingSince);
      if (decision === "lost") lost(session);
      if (decision === "stop") finish(session, null, result.error);
      return;
    }
    session.failingSince = null;
    const update = result.data;
    const { state, steps } = onCallUpdate(session.negotiation, update, session.stream !== null && session.iceServers !== null);
    session.negotiation = state;
    if (JSON.stringify(session.call) !== JSON.stringify(update.call)) {
      session.call = update.call;
      patch(session, { call: update.call });
    }
    for (const step of steps) {
      if (step.type === "finish") {
        finish(session, step.notice);
        return;
      }
      // Um passo de cada vez, na ordem; se a oferta ou a resposta falhar, a chamada não conecta.
      session.work = session.work.then(() => runStep(session, step)).catch(() => lost(session));
    }
  }

  /** Sem chamada nesta tela: a pessoa está ligando? Há chamada minha em outra janela? */
  async function pollCurrent() {
    if (checking.current) return;
    checking.current = true;
    const result = await request<{ call: Call | null }>(`${BASE}/chamada`, errors);
    checking.current = false;
    if (gone.current || current.current || startingNow.current) return;
    if (!result.ok) {
      // Central fora do ar já aparece na fila; aqui só a sessão expirada importa.
      leaveIfNeeded(result.error);
      return;
    }
    const call = result.data?.call ?? null;
    const action = currentCallAction(call, dismissed.current);
    if (call && action === "ring") {
      adopt(newSession(call, null, null));
      return;
    }
    const other = call && action === "elsewhere" ? call : null;
    setElsewhere((value) => (JSON.stringify(value) === JSON.stringify(other) ? value : other));
  }

  const tick = useEffectEvent(() => {
    const session = current.current;
    if (session) {
      if (session.connected) setNow(Date.now());
      void pollCall(session);
      return;
    }
    ticks.current += 1;
    if (ticks.current % CURRENT_EVERY === 1) void pollCurrent();
  });

  /** Saiu da tela: microfone, câmera e conexão são soltos; a chamada que já era minha é encerrada. */
  const leave = useEffectEvent(() => {
    gone.current = true;
    const session = current.current;
    if (!session || session.closed) return;
    const mine = session.call.fromSupport || session.stream !== null;
    release(session);
    current.current = null;
    if (mine) void act(endCall(session.call.id), errors.FA001);
  });

  useEffect(() => {
    gone.current = false;
    // Continua mesmo com a aba escondida: a chamada precisa tocar e a central precisa saber que este lado está presente.
    const timer = window.setInterval(() => tick(), CALL_POLL_MS);
    return () => {
      window.clearInterval(timer);
      leave();
    };
  }, []);

  useEffect(() => {
    if (notice === null) return;
    const timer = window.setTimeout(() => setNotice(null), 8000);
    return () => window.clearTimeout(timer);
  }, [notice]);

  async function start(conversationId: string, kind: CallKind) {
    if (current.current || startingNow.current) return;
    startingNow.current = true;
    setStarting(true);
    setProblem(null);
    setNotice(null);
    try {
      // Microfone e câmera antes de ligar: sem eles a pessoa nem chega a ser chamada.
      const stream = await openMedia(kind);
      if (!stream) {
        setProblem(errors.FA251);
        return;
      }
      const result = await act<CallSetup>(startCall(conversationId, uuidv7(), kind), errors.FA001);
      if (!result.ok) {
        stopTracks(stream);
        if (!leaveIfNeeded(result.error)) setProblem(result.error);
        return;
      }
      if (gone.current) {
        stopTracks(stream);
        void act(endCall(result.data.call.id), errors.FA001);
        return;
      }
      adopt(newSession(result.data.call, result.data.iceServers, stream));
    } finally {
      startingNow.current = false;
      setStarting(false);
    }
  }

  async function answer() {
    const session = current.current;
    if (!session || session.stream || session.answering) return;
    session.answering = true;
    patch(session, { answering: true });
    setProblem(null);
    // Microfone e câmera antes de atender; sem eles a chamada continua tocando e o atendente decide.
    const stream = await openMedia(session.call.kind);
    if (!stream || session.closed) {
      stopTracks(stream);
      session.answering = false;
      patch(session, { answering: false });
      if (!stream && !session.closed) setProblem(errors.FA251);
      return;
    }
    const result = await act<CallSetup>(answerCall(session.call.id, true), errors.FA001);
    session.answering = false;
    if (session.closed) {
      // Fechou enquanto atendia (recusou, saiu da tela): a chamada não fica aberta sem ninguém.
      stopTracks(stream);
      if (result.ok) void act(endCall(session.call.id), errors.FA001);
      return;
    }
    if (!result.ok) {
      stopTracks(stream);
      patch(session, { answering: false });
      if (leaveIfNeeded(result.error)) return;
      // Já não toca mais (FA248): o painel fecha e fica a mensagem da central.
      if (result.error.code === "FA248") finish(session, null, result.error);
      else setProblem(result.error);
      return;
    }
    session.stream = stream;
    session.iceServers = result.data.iceServers;
    session.call = result.data.call;
    patch(session, { call: result.data.call, local: stream, answering: false });
  }

  function decline() {
    const session = current.current;
    if (!session) return;
    finish(session, null);
    setProblem(null);
    void act(answerCall(session.call.id, false), errors.FA001);
  }

  function hangUp() {
    const session = current.current;
    if (!session) return;
    finish(session, "Chamada encerrada");
    void act(endCall(session.call.id), errors.FA001);
  }

  async function endElsewhere() {
    if (!elsewhere) return;
    const { id } = elsewhere;
    dismiss(id);
    setElsewhere(null);
    const result = await act(endCall(id), errors.FA001);
    if (!result.ok && !leaveIfNeeded(result.error)) setProblem(result.error);
  }

  function toggleMute() {
    const session = current.current;
    if (!session?.stream || !view) return;
    const muted = !view.muted;
    session.stream.getAudioTracks().forEach((track) => {
      track.enabled = !muted;
    });
    patch(session, { muted });
  }

  function toggleCamera() {
    const session = current.current;
    if (!session?.stream || !view) return;
    const cameraOff = !view.cameraOff;
    session.stream.getVideoTracks().forEach((track) => {
      track.enabled = !cameraOff;
    });
    patch(session, { cameraOff });
  }

  return {
    busy: starting || view !== null || elsewhere !== null,
    start: (conversationId, kind) => void start(conversationId, kind),
    view,
    elsewhere,
    problem,
    notice,
    now,
    answer: () => void answer(),
    decline,
    hangUp,
    endElsewhere: () => void endElsewhere(),
    toggleMute,
    toggleCamera,
    closeProblem: () => setProblem(null),
    closeNotice: () => setNotice(null),
  };
}

/** Toque discreto feito pelo navegador (sem arquivo de som). Se o som está bloqueado, fica em silêncio. */
function startRing(): () => void {
  let context: AudioContext | null = null;
  let timer = 0;
  try {
    context = new AudioContext();
    const audio = context;
    const beep = () => {
      try {
        if (audio.state !== "running") {
          // O navegador só libera o som depois de um clique na página.
          void audio.resume().catch(() => undefined);
          return;
        }
        for (const offset of [0, 0.3]) {
          const oscillator = audio.createOscillator();
          const gain = audio.createGain();
          const at = audio.currentTime + offset;
          oscillator.type = "sine";
          oscillator.frequency.value = 660;
          gain.gain.setValueAtTime(0.0001, at);
          gain.gain.exponentialRampToValueAtTime(0.08, at + 0.03);
          gain.gain.exponentialRampToValueAtTime(0.0001, at + 0.22);
          oscillator.connect(gain).connect(audio.destination);
          oscillator.start(at);
          oscillator.stop(at + 0.25);
        }
      } catch {
        // Sem som: o painel continua na tela.
      }
    };
    beep();
    timer = window.setInterval(beep, 2500);
  } catch {
    // Navegador sem som liberado.
  }
  return () => {
    window.clearInterval(timer);
    void context?.close().catch(() => undefined);
  };
}

/** Liga o áudio ou o vídeo ao elemento da tela e toca (o bloqueio do navegador não vira erro). */
function useStream<T extends HTMLMediaElement>(stream: MediaStream | null) {
  const element = useRef<T>(null);
  useEffect(() => {
    const media = element.current;
    if (!media) return;
    media.srcObject = stream;
    if (stream) void media.play().catch(() => undefined);
    return () => {
      media.srcObject = null;
    };
  }, [stream]);
  return element;
}

function RemoteAudio({ stream }: { stream: MediaStream | null }) {
  const element = useStream<HTMLAudioElement>(stream);
  return <audio ref={element} autoPlay />;
}

function VideoView({ stream, own, label }: { stream: MediaStream | null; own?: boolean; label: string }) {
  const element = useStream<HTMLVideoElement>(stream);
  // A própria imagem fica sem som (senão o atendente se ouve); a do outro lado toca sempre.
  return <video ref={element} className={own ? look.callSelf : look.callRemote} autoPlay playsInline muted={own} aria-label={label} />;
}

/** Painel das chamadas, acima da fila e da conversa: fica à vista em qualquer ponto do atendimento. */
export function CallPanel({ calls }: { calls: SupportCalls }) {
  const { view, elsewhere, problem, notice } = calls;
  const phase = view ? callPhase(view.call, view.connectedAt !== null) : null;
  const ringing = phase === "incoming";

  useEffect(() => {
    if (!ringing) return;
    return startRing();
  }, [ringing]);

  if (!view && !elsewhere && !problem && !notice) return null;
  const name = view ? callerName(view.call) : "";
  const video = view?.call.kind === "video";

  return (
    <div className={look.callArea}>
      {view && phase === "incoming" && (
        <section className={look.call} data-phase="incoming" aria-label="Chamada recebida">
          <p className={look.callInfo} role="alert">
            <span className={look.callAvatar} aria-hidden="true">
              📞
            </span>
            <strong>{incomingLabel(view.call)}</strong>
          </p>
          <div className={look.callActions}>
            <button type="submit" onClick={calls.answer} disabled={view.answering}>
              {view.answering ? "Atendendo..." : "Atender"}
            </button>
            <button type="button" className={look.callEnd} onClick={calls.decline}>
              Recusar
            </button>
          </div>
        </section>
      )}

      {view && phase && phase !== "incoming" && (
        <section className={look.call} data-kind={view.call.kind} aria-label={`Chamada de ${kindLabel(view.call.kind)} com ${name}`}>
          {video ? (
            <div className={look.callStage}>
              <VideoView stream={view.remote} label={`Vídeo de ${name}`} />
              <VideoView stream={view.local} own label="Sua câmera" />
            </div>
          ) : (
            <RemoteAudio stream={view.remote} />
          )}
          <div className={look.callInfo}>
            {!video && (
              <span className={look.callAvatar} aria-hidden="true">
                {name.slice(0, 1).toUpperCase()}
              </span>
            )}
            <span>
              <strong>{name}</strong>
              <span className={look.callStatus} role={phase === "connected" ? "timer" : "status"} aria-label={phase === "connected" ? "Duração da chamada" : undefined}>
                {statusLabel(phase, durationLabel(callSeconds(view.connectedAt, calls.now)))}
              </span>
            </span>
          </div>
          <div className={look.callActions}>
            <button type="button" onClick={calls.toggleMute} aria-pressed={view.muted} aria-label={view.muted ? "Ligar o microfone" : "Silenciar o microfone"}>
              <span aria-hidden="true">{view.muted ? "🔇" : "🎤"}</span> {view.muted ? "Microfone desligado" : "Microfone"}
            </button>
            {video && (
              <button type="button" onClick={calls.toggleCamera} aria-pressed={view.cameraOff} aria-label={view.cameraOff ? "Ligar a câmera" : "Desligar a câmera"}>
                <span aria-hidden="true">{view.cameraOff ? "🚫" : "📷"}</span> {view.cameraOff ? "Câmera desligada" : "Câmera"}
              </button>
            )}
            <button type="button" className={look.callEnd} onClick={calls.hangUp} aria-label={`Encerrar a chamada com ${name}`}>
              Encerrar
            </button>
          </div>
        </section>
      )}

      {!view && elsewhere && (
        <p className={look.callNote} role="status">
          <span>
            Há uma chamada de {kindLabel(elsewhere.kind)} com {callerName(elsewhere)} aberta em outra janela.
          </span>
          <button type="button" onClick={calls.endElsewhere}>
            Encerrar chamada
          </button>
        </p>
      )}

      {notice && (
        <p className={look.callNote} role="status">
          <span>{notice}</span>
          <button type="button" onClick={calls.closeNotice}>
            Fechar aviso
          </button>
        </p>
      )}

      {problem && (
        <div className={look.callProblem}>
          <ErrorNotice error={problem} />
          <button type="button" onClick={calls.closeProblem}>
            Fechar aviso
          </button>
        </div>
      )}
    </div>
  );
}
