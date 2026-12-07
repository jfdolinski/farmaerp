/** Chamadas de áudio e vídeo do suporte (lógica sem tela): situação, recados de conexão e rótulos. */

export type CallKind = "audio" | "video";
export type CallStatus = "ringing" | "active" | "ended" | "declined" | "missed" | "canceled";
export type SignalKind = "offer" | "answer" | "candidate";

export interface Call {
  id: string;
  conversationId: string;
  kind: CallKind;
  status: CallStatus;
  /** Verdadeiro quando foi o atendente (esta tela) quem ligou. */
  fromSupport: boolean;
  userName: string | null;
  agentName: string | null;
  startedAt: string;
  answeredAt: string | null;
  endedAt: string | null;
}

/** Servidor de apoio à conexão, do jeito que o navegador recebe. */
export interface IceServer {
  urls: string[];
  username?: string;
  credential?: string;
}

export interface CallSetup {
  call: Call;
  iceServers: IceServer[];
}

export interface CallSignal {
  seq: number;
  kind: SignalKind;
  payload: string;
}

/** Resposta da consulta de segundo em segundo: a situação e os recados novos do outro lado. */
export interface CallUpdate {
  call: Call;
  signals: CallSignal[];
}

/** Caminho de rede, como o navegador e o app trocam. */
export interface CandidateInit {
  candidate: string;
  sdpMid: string | null;
  sdpMLineIndex: number | null;
}

/** A consulta da chamada na tela, de segundo em segundo (é ela que diz à central que este lado está presente). */
export const CALL_POLL_MS = 1000;
/** Sem chamada na tela, a chamada atual é consultada na cadência da fila (a cada 4 consultas de 1 s). */
export const CURRENT_EVERY = 4;
/** Tempo para a conexão fechar depois de a chamada ser atendida; o mesmo para a central ficar sem responder. */
export const CONNECT_TIMEOUT_MS = 30_000;
/** Tamanho máximo de um recado de conexão (o mesmo que a API aceita). */
export const MAX_SIGNAL = 20_000;

/** A chamada ainda toca ou está em andamento. */
export function isOpen(status: CallStatus): boolean {
  return status === "ringing" || status === "active";
}

/** O que o navegador pede: só microfone na chamada de áudio; microfone e câmera na de vídeo. */
export function mediaConstraints(kind: CallKind): { audio: true; video: boolean } {
  return { audio: true, video: kind === "video" };
}

/** O recado cabe no que a central aceita. */
export function signalFits(payload: string): boolean {
  return payload.length > 0 && payload.length <= MAX_SIGNAL;
}

/** Caminho de rede no formato combinado com o app; nulo quando não há o que mandar (fim da lista). */
export function encodeCandidate(candidate: { candidate?: string | null; sdpMid?: string | null; sdpMLineIndex?: number | null }): string | null {
  if (!candidate.candidate) return null;
  const payload = JSON.stringify({
    candidate: candidate.candidate,
    sdpMid: candidate.sdpMid ?? null,
    sdpMLineIndex: candidate.sdpMLineIndex ?? null,
  });
  return signalFits(payload) ? payload : null;
}

/** Lê o caminho de rede que o outro lado mandou; nulo quando não dá para usar. */
export function decodeCandidate(payload: string): CandidateInit | null {
  let value: unknown;
  try {
    value = JSON.parse(payload);
  } catch {
    return null;
  }
  if (typeof value !== "object" || value === null) return null;
  const { candidate, sdpMid, sdpMLineIndex } = value as Record<string, unknown>;
  if (typeof candidate !== "string" || candidate === "") return null;
  const mid = typeof sdpMid === "string" ? sdpMid : null;
  const line = typeof sdpMLineIndex === "number" && Number.isInteger(sdpMLineIndex) && sdpMLineIndex >= 0 ? sdpMLineIndex : null;
  // Sem dizer a que parte da chamada pertence, o navegador recusa.
  if (mid === null && line === null) return null;
  return { candidate, sdpMid: mid, sdpMLineIndex: line };
}

/** O que o painel da chamada mostra. */
export type CallPhase = "incoming" | "outgoing" | "connecting" | "connected";

export function callPhase(call: Pick<Call, "status" | "fromSupport">, connected: boolean): CallPhase | null {
  if (call.status === "ringing") return call.fromSupport ? "outgoing" : "incoming";
  if (call.status === "active") return connected ? "connected" : "connecting";
  return null;
}

/** Até onde a conexão já foi combinada com o outro lado. */
export interface Negotiation {
  /** Último recado do outro lado já tratado (a consulta seguinte pede só o que vem depois). */
  lastSeq: number;
  /** O prazo para conectar já começou a contar. */
  watching: boolean;
  /** Quem ligou já fez a oferta. */
  offerMade: boolean;
  /** A descrição do outro lado já foi aplicada (ou está na fila de passos, antes dos caminhos de rede). */
  remoteSet: boolean;
  /** Caminhos de rede que chegaram antes da descrição do outro lado. */
  queued: CandidateInit[];
}

export function newNegotiation(): Negotiation {
  return { lastSeq: 0, watching: false, offerMade: false, remoteSet: false, queued: [] };
}

/** Passo que a tela executa, um de cada vez e na ordem. */
export type CallStep =
  /** Começa a contar o prazo para conectar. */
  | { type: "watch" }
  /** Quem ligou: cria a oferta e manda. */
  | { type: "offer" }
  /** Quem atendeu: aplica a oferta, cria a resposta e manda. */
  | { type: "answer"; sdp: string }
  /** Quem ligou: aplica a resposta. */
  | { type: "remote"; sdp: string }
  | { type: "candidate"; candidate: CandidateInit }
  /** A chamada acabou: solta tudo e fecha o painel com o aviso (nulo: sem aviso). */
  | { type: "finish"; notice: string | null };

/**
 * O que fazer com cada resposta da consulta. `ready` diz que este lado já tem microfone/câmera e os
 * servidores de apoio; sem isso os recados ficam para a consulta seguinte (a posição não avança).
 * Quem ligou só faz a oferta depois de ver a chamada atendida; quem atendeu espera a oferta. Caminhos
 * de rede que chegam antes da descrição do outro lado esperam e entram logo depois dela.
 */
export function onCallUpdate(state: Negotiation, update: CallUpdate, ready: boolean): { state: Negotiation; steps: CallStep[] } {
  const { call } = update;
  if (!isOpen(call.status)) return { state, steps: [{ type: "finish", notice: endNotice(call) }] };
  if (call.status !== "active" || !ready) return { state, steps: [] };

  const next: Negotiation = { ...state, queued: [...state.queued] };
  const steps: CallStep[] = [];
  if (!next.watching) {
    next.watching = true;
    steps.push({ type: "watch" });
  }
  if (call.fromSupport && !next.offerMade) {
    next.offerMade = true;
    steps.push({ type: "offer" });
  }
  const expected: SignalKind = call.fromSupport ? "answer" : "offer";
  for (const signal of [...(update.signals ?? [])].sort((a, b) => a.seq - b.seq)) {
    if (signal.seq <= next.lastSeq) continue;
    next.lastSeq = signal.seq;
    if (signal.kind === "candidate") {
      const candidate = decodeCandidate(signal.payload);
      if (!candidate) continue;
      if (next.remoteSet) steps.push({ type: "candidate", candidate });
      else next.queued.push(candidate);
      continue;
    }
    // Só vale a primeira descrição, e só a do papel do outro lado.
    if (signal.kind !== expected || next.remoteSet || signal.payload === "") continue;
    next.remoteSet = true;
    steps.push(call.fromSupport ? { type: "remote", sdp: signal.payload } : { type: "answer", sdp: signal.payload });
    for (const candidate of next.queued) steps.push({ type: "candidate", candidate });
    next.queued = [];
  }
  return { state: next, steps };
}

/** O que a tela faz quando a consulta da chamada falha: espera, desiste da chamada ou mostra o erro. */
export function pollFailure(error: { code: string; retryable?: boolean }, failingMs: number): "wait" | "lost" | "stop" {
  if (error.code !== "FA001" && error.retryable !== true) return "stop";
  return failingMs >= CONNECT_TIMEOUT_MS ? "lost" : "wait";
}

/**
 * O que fazer com a chamada atual quando não há chamada nesta tela: tocar (a pessoa está ligando),
 * avisar que ela está em outra janela deste atendente, ou nada. `dismissed` são as chamadas que esta
 * tela acabou de fechar (a resposta de uma consulta antiga não as traz de volta).
 */
export function currentCallAction(call: Call | null, dismissed: readonly string[] = []): "none" | "ring" | "elsewhere" {
  if (!call || !isOpen(call.status) || dismissed.includes(call.id)) return "none";
  return call.status === "ringing" && !call.fromSupport ? "ring" : "elsewhere";
}

const KIND: Record<CallKind, string> = { audio: "áudio", video: "vídeo" };

export function kindLabel(kind: CallKind): string {
  return KIND[kind] ?? KIND.audio;
}

/** Nome da pessoa do outro lado. */
export function callerName(call: Pick<Call, "userName">): string {
  return call.userName?.trim() || "A pessoa";
}

/** Aviso da chamada que chega. */
export function incomingLabel(call: Pick<Call, "userName" | "kind">): string {
  return `${callerName(call)} está ligando (${kindLabel(call.kind)})`;
}

/** Situação no painel; `elapsed` é a duração já formatada (m:ss) da chamada conectada. */
export function statusLabel(phase: CallPhase, elapsed: string): string {
  if (phase === "incoming") return "Chamada recebida";
  if (phase === "outgoing") return "Chamando…";
  if (phase === "connecting") return "Conectando…";
  return elapsed;
}

/** Segundos de chamada conectada. */
export function callSeconds(connectedAt: number | null, now: number): number {
  if (connectedAt === null) return 0;
  return Math.max(0, Math.floor((now - connectedAt) / 1000));
}

/** Aviso curto de como a chamada terminou (nulo: quem recusou foi o próprio atendente). */
export function endNotice(call: Pick<Call, "status" | "fromSupport" | "userName">): string | null {
  const name = callerName(call);
  if (call.status === "declined") return call.fromSupport ? `${name} recusou a chamada` : null;
  if (call.status === "missed") return call.fromSupport ? `${name} não atendeu` : `Chamada perdida de ${name}`;
  if (call.status === "canceled" && !call.fromSupport) return `${name} desistiu da chamada`;
  return "Chamada encerrada";
}

/** Rótulos dos botões de ligar, para leitor de tela. */
export function startLabel(kind: CallKind, userName: string | null): string {
  return `Ligar por ${kindLabel(kind)} para ${userName?.trim() || "a pessoa"}`;
}
