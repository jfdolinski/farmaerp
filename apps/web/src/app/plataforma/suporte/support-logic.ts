/** Atendimento do suporte (lógica sem tela): fila, linha do tempo da conversa, anexos e rótulos. */

export type ConversationStatus = "waiting" | "attending" | "closed";
export type MessageKind = "text" | "image" | "audio" | "video";
export type AttachmentKind = Exclude<MessageKind, "text">;

export interface QueueItem {
  id: string;
  status: ConversationStatus;
  userName: string;
  groupName: string;
  branches: string[];
  assignedName: string | null;
  mine: boolean;
  waitingSince: string;
  lastMessageAt: string | null;
  unread: number;
  preview: string | null;
}

export interface MessageFile {
  mime: string;
  size: number;
  durationSeconds: number | null;
  expired: boolean;
}

export interface Message {
  id: string;
  seq: number;
  fromSupport: boolean;
  authorName: string;
  kind: MessageKind;
  body: string;
  sentAt: string;
  file: MessageFile | null;
}

export interface ConversationEvent {
  event: "opened" | "taken" | "released" | "closed" | "reopened";
  actorName: string;
  at: string;
  afterSeq: number;
}

export interface Conversation {
  id: string;
  status: ConversationStatus;
  userName: string;
  groupName: string;
  branches: string[];
  assignedName: string | null;
  mine: boolean;
  userReceivedSeq: number;
  userReadSeq: number;
  messages: Message[];
  events: ConversationEvent[];
}

/** Mensagem que a tela já mostra e a central ainda não confirmou. */
export interface PendingMessage {
  id: string;
  kind: MessageKind;
  body: string;
  createdAt: string;
  state: "sending" | "failed";
}

export const MAX_TEXT = 4000;
export const MAX_AUDIO_SECONDS = 300;
const MB = 1024 * 1024;

/** Os mesmos tipos e tamanhos que o banco aceita (app.check_support_attachment). */
const ATTACHMENT_RULES: Record<AttachmentKind, { mimes: string[]; maxBytes: number }> = {
  image: { mimes: ["image/jpeg", "image/png", "image/webp"], maxBytes: 10 * MB },
  audio: { mimes: ["audio/mp4", "audio/aac", "audio/mpeg", "audio/ogg", "audio/webm"], maxBytes: 10 * MB },
  video: { mimes: ["video/mp4", "video/webm", "video/3gpp", "video/quicktime"], maxBytes: 50 * MB },
};

/** Tipos que a escolha de arquivo oferece. */
export const ATTACHMENT_ACCEPT = Object.values(ATTACHMENT_RULES)
  .flatMap((rule) => rule.mimes)
  .join(",");

/**
 * UUID v7 (o banco recusa outras versões): 48 bits do relógio em milissegundos e o resto ao acaso.
 * O relógio e o acaso entram por parâmetro só para os testes.
 */
export function uuidv7(
  now: number = Date.now(),
  random: (bytes: Uint8Array) => Uint8Array = (bytes) => crypto.getRandomValues(bytes),
): string {
  const bytes = random(new Uint8Array(16));
  let time = Math.floor(now);
  for (let index = 5; index >= 0; index -= 1) {
    bytes[index] = time % 256;
    time = Math.floor(time / 256);
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  const hex = Array.from(bytes, (byte) => byte.toString(16).padStart(2, "0")).join("");
  return `${hex.slice(0, 8)}-${hex.slice(8, 12)}-${hex.slice(12, 16)}-${hex.slice(16, 20)}-${hex.slice(20)}`;
}

/** A fila nos três grupos da tela, na ordem em que a central mandou. */
export function groupQueue(items: QueueItem[]): Record<ConversationStatus, QueueItem[]> {
  const groups: Record<ConversationStatus, QueueItem[]> = { waiting: [], attending: [], closed: [] };
  for (const item of items) groups[item.status]?.push(item);
  return groups;
}

const PREVIEW: Record<string, string> = { image: "Imagem", audio: "Áudio", video: "Vídeo" };

/** Prévia da última mensagem; anexo aparece pelo nome do tipo. */
export function previewLabel(preview: string | null): string {
  if (preview === null || preview === "") return "Sem mensagens";
  return PREVIEW[preview] ?? preview;
}

/** Quem está atendendo, do jeito que a fila mostra. */
export function assigneeLabel(item: { assignedName: string | null; mine: boolean; status: ConversationStatus }): string | null {
  if (item.status === "waiting") return null;
  if (item.mine) return "com você";
  return item.assignedName ? `com ${item.assignedName}` : null;
}

/** Há quanto tempo (espera na fila, última mensagem). */
export function elapsedLabel(since: string | null, now: number): string {
  if (!since) return "";
  const minutes = Math.floor((now - new Date(since).getTime()) / 60_000);
  if (!Number.isFinite(minutes)) return "";
  if (minutes < 1) return "agora";
  if (minutes < 60) return `há ${minutes} min`;
  const hours = Math.floor(minutes / 60);
  if (hours < 24) return `há ${hours} h`;
  const days = Math.floor(hours / 24);
  return days === 1 ? "há 1 dia" : `há ${days} dias`;
}

/** O tempo que a fila mostra em cada conversa: a espera, ou a última mensagem nas outras. */
export function queueTimeLabel(item: QueueItem, now: number): string {
  if (item.status === "waiting") {
    const elapsed = elapsedLabel(item.waitingSince, now);
    return elapsed === "agora" ? "chegou agora" : `espera ${elapsed}`;
  }
  return elapsedLabel(item.lastMessageAt ?? item.waitingSince, now);
}

const ZONE = "America/Sao_Paulo";

/** Hora da mensagem; com o dia quando não é de hoje (horário de Brasília). */
export function timeLabel(value: string, now: number): string {
  const date = new Date(value);
  if (Number.isNaN(date.getTime())) return "";
  const day = (moment: Date | number) => new Date(moment).toLocaleDateString("en-CA", { timeZone: ZONE });
  const time = date.toLocaleTimeString("pt-BR", { hour: "2-digit", minute: "2-digit", timeZone: ZONE });
  if (day(date) === day(now)) return time;
  const [year, month, dayOfMonth] = day(date).split("-");
  const sameYear = year === day(now).slice(0, 4);
  return `${dayOfMonth}/${month}${sameYear ? "" : `/${year}`} ${time}`;
}

const EVENT: Record<ConversationEvent["event"], string> = {
  opened: "abriu a conversa",
  taken: "pegou a conversa",
  released: "devolveu a conversa à fila",
  closed: "encerrou a conversa",
  reopened: "reabriu a conversa",
};

export function eventLabel(event: ConversationEvent): string {
  return `${event.actorName || "Alguém"} ${EVENT[event.event] ?? "alterou a conversa"}`;
}

export type MessageStatus = "sent" | "delivered" | "read";

/** Situação de uma mensagem do suporte: até onde a pessoa recebeu e leu. */
export function messageStatus(seq: number, marks: { userReceivedSeq: number; userReadSeq: number }): MessageStatus {
  if (seq <= marks.userReadSeq) return "read";
  if (seq <= marks.userReceivedSeq) return "delivered";
  return "sent";
}

export const STATUS_LABEL: Record<MessageStatus, string> = { sent: "Enviada", delivered: "Entregue", read: "Lida" };

/** Junta as mensagens que chegaram às que a tela já tem: sem repetir, na ordem da conversa. */
export function mergeMessages(current: Message[], incoming: Message[]): Message[] {
  if (incoming.length === 0) return current;
  const byId = new Map(current.map((message) => [message.id, message]));
  for (const message of incoming) byId.set(message.id, message);
  return [...byId.values()].sort((a, b) => a.seq - b.seq);
}

/**
 * A conversa depois de uma consulta só das novidades: situação e eventos novos, mensagens somadas.
 * Sem nada novo, devolve a mesma conversa (a tela não redesenha).
 */
export function mergeConversation(current: Conversation, update: Conversation): Conversation {
  const messages = mergeMessages(current.messages, update.messages);
  const meta = (conversation: Conversation) => JSON.stringify({ ...conversation, messages: null });
  if (messages === current.messages && meta(current) === meta(update)) return current;
  return { ...update, messages };
}

/** Maior posição que a tela já tem (a próxima consulta pede só o que vem depois). */
export function lastSeq(messages: Message[]): number {
  return messages.reduce((max, message) => Math.max(max, message.seq), 0);
}

export type TimelineEntry =
  | { type: "message"; key: string; message: Message }
  | { type: "event"; key: string; event: ConversationEvent }
  | { type: "pending"; key: string; pending: PendingMessage };

/**
 * A conversa na ordem em que aconteceu: cada evento entra logo depois da mensagem de posição
 * `afterSeq`. Eventos de antes do trecho carregado (só as mensagens mais recentes vêm) ficam de fora;
 * as mensagens ainda em envio vão no fim.
 */
export function buildTimeline(messages: Message[], events: ConversationEvent[], pending: PendingMessage[] = []): TimelineEntry[] {
  const ordered = [...messages].sort((a, b) => a.seq - b.seq);
  const firstSeq = ordered.length > 0 ? ordered[0].seq : 0;
  const visible = events
    .map((event, index) => ({ event, index }))
    .filter(({ event }) => firstSeq <= 1 || event.afterSeq >= firstSeq - 1)
    .sort((a, b) => a.event.afterSeq - b.event.afterSeq || a.index - b.index);
  const sent = new Set(ordered.map((message) => message.id));
  const entries: TimelineEntry[] = [];
  let next = 0;
  const flush = (beforeSeq: number) => {
    while (next < visible.length && visible[next].event.afterSeq < beforeSeq) {
      const { event, index } = visible[next];
      entries.push({ type: "event", key: `event-${index}-${event.at}`, event });
      next += 1;
    }
  };
  for (const message of ordered) {
    flush(message.seq);
    entries.push({ type: "message", key: message.id, message });
  }
  flush(Number.POSITIVE_INFINITY);
  for (const item of pending) {
    // A central já confirmou: a mensagem de verdade está na lista.
    if (!sent.has(item.id)) entries.push({ type: "pending", key: item.id, pending: item });
  }
  return entries;
}

/** Nomes que alguns navegadores dão aos mesmos formatos. */
const MIME_ALIAS: Record<string, string> = {
  "image/jpg": "image/jpeg",
  "audio/mp3": "audio/mpeg",
  "audio/x-m4a": "audio/mp4",
  "audio/m4a": "audio/mp4",
};

/** Tipo sem os parâmetros ("audio/webm;codecs=opus" vira "audio/webm") e com o nome que o banco conhece. */
export function baseMime(mime: string): string {
  const base = mime.split(";")[0].trim().toLowerCase();
  return MIME_ALIAS[base] ?? base;
}

export type AttachmentCheck = { ok: true; kind: AttachmentKind; mime: string } | { ok: false; code: "FA594" | "FA595" };

/** As regras do banco, ditas antes de enviar: tipo aceito, tamanho e duração do áudio. */
export function checkAttachment(file: { mime: string; size: number; durationSeconds?: number | null }): AttachmentCheck {
  const mime = baseMime(file.mime);
  const kind = (Object.keys(ATTACHMENT_RULES) as AttachmentKind[]).find((name) => ATTACHMENT_RULES[name].mimes.includes(mime));
  if (!kind || file.size < 1) return { ok: false, code: "FA594" };
  if (file.size > ATTACHMENT_RULES[kind].maxBytes) return { ok: false, code: "FA595" };
  if (kind === "audio" && file.durationSeconds != null && file.durationSeconds > MAX_AUDIO_SECONDS) {
    return { ok: false, code: "FA595" };
  }
  return { ok: true, kind, mime };
}

/** Texto que pode ser enviado: não vazio e até 4.000 caracteres (contados como o banco conta). */
export function textProblem(body: string): "FA593" | null {
  return body.trim() === "" || [...body].length > MAX_TEXT ? "FA593" : null;
}

/** Duração em minutos e segundos (1:05). */
export function durationLabel(seconds: number): string {
  const total = Math.max(0, Math.round(seconds));
  return `${Math.floor(total / 60)}:${String(total % 60).padStart(2, "0")}`;
}

/** O que o atendente pode fazer com a conversa aberta. */
export type ConversationMode = "take" | "mine" | "other";

export function conversationMode(conversation: { status: ConversationStatus; mine: boolean }): ConversationMode {
  if (conversation.status !== "attending") return "take";
  return conversation.mine ? "mine" : "other";
}

/** Texto do tipo de anexo nas mensagens em envio. */
export const KIND_LABEL: Record<AttachmentKind, string> = { image: "Imagem", audio: "Áudio", video: "Vídeo" };
