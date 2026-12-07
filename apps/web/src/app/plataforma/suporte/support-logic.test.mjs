import assert from "node:assert/strict";
import { test } from "node:test";
import {
  assigneeLabel, buildTimeline, checkAttachment, conversationMode, durationLabel, elapsedLabel, eventLabel, groupQueue,
  lastSeq, mergeConversation, mergeMessages, messageStatus, previewLabel, queueTimeLabel, textProblem, timeLabel, uuidv7,
} from "./support-logic.ts";

const NOW = Date.parse("2026-12-07T15:00:00Z");
const item = (overrides = {}) => ({
  id: "c1", status: "waiting", userName: "Ana", groupName: "Farmácia Sol", branches: ["Centro"], assignedName: null,
  mine: false, waitingSince: "2026-12-07T14:50:00Z", lastMessageAt: "2026-12-07T14:55:00Z", unread: 1, preview: "Oi", ...overrides,
});
const message = (seq, overrides = {}) => ({
  id: `m${seq}`, seq, fromSupport: false, authorName: "Ana", kind: "text", body: `texto ${seq}`,
  sentAt: "2026-12-07T14:00:00Z", file: null, ...overrides,
});
const event = (name, afterSeq, actorName = "Bia") => ({ event: name, actorName, at: `2026-12-07T14:0${afterSeq}:00Z`, afterSeq });

test("uuidv7: versão 7, variante RFC, relógio nos 48 primeiros bits e ordem pelo tempo", () => {
  const id = uuidv7(0x0123456789ab, (bytes) => bytes.fill(0xff));
  assert.equal(id, "01234567-89ab-7fff-bfff-ffffffffffff");
  assert.match(uuidv7(), /^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/);
  assert.notEqual(uuidv7(NOW), uuidv7(NOW));
  assert.ok(uuidv7(NOW) < uuidv7(NOW + 1));
});

test("groupQueue: separa nos três grupos mantendo a ordem da central", () => {
  const groups = groupQueue([
    item({ id: "a" }), item({ id: "b" }), item({ id: "c", status: "attending" }), item({ id: "d", status: "closed" }),
  ]);
  assert.deepEqual(groups.waiting.map((row) => row.id), ["a", "b"]);
  assert.deepEqual(groups.attending.map((row) => row.id), ["c"]);
  assert.deepEqual(groups.closed.map((row) => row.id), ["d"]);
  assert.deepEqual(groupQueue([]), { waiting: [], attending: [], closed: [] });
});

test("previewLabel: anexo pelo nome do tipo, texto como veio", () => {
  assert.equal(previewLabel("image"), "Imagem");
  assert.equal(previewLabel("audio"), "Áudio");
  assert.equal(previewLabel("video"), "Vídeo");
  assert.equal(previewLabel("Bom dia"), "Bom dia");
  assert.equal(previewLabel(null), "Sem mensagens");
});

test("assigneeLabel: com você, com o atendente, ou nada na fila", () => {
  assert.equal(assigneeLabel(item()), null);
  assert.equal(assigneeLabel(item({ status: "attending", mine: true, assignedName: "Eu" })), "com você");
  assert.equal(assigneeLabel(item({ status: "attending", assignedName: "Bia" })), "com Bia");
  assert.equal(assigneeLabel(item({ status: "closed", assignedName: "Bia" })), "com Bia");
  assert.equal(assigneeLabel(item({ status: "closed" })), null);
});

test("elapsedLabel e queueTimeLabel: minutos, horas e dias", () => {
  assert.equal(elapsedLabel("2026-12-07T14:59:40Z", NOW), "agora");
  assert.equal(elapsedLabel("2026-12-07T14:50:00Z", NOW), "há 10 min");
  assert.equal(elapsedLabel("2026-12-07T12:10:00Z", NOW), "há 2 h");
  assert.equal(elapsedLabel("2026-12-06T12:00:00Z", NOW), "há 1 dia");
  assert.equal(elapsedLabel("2026-12-01T12:00:00Z", NOW), "há 6 dias");
  assert.equal(elapsedLabel("2026-12-07T15:00:30Z", NOW), "agora");
  assert.equal(elapsedLabel(null, NOW), "");
  assert.equal(queueTimeLabel(item(), NOW), "espera há 10 min");
  assert.equal(queueTimeLabel(item({ waitingSince: "2026-12-07T14:59:50Z" }), NOW), "chegou agora");
  assert.equal(queueTimeLabel(item({ status: "attending" }), NOW), "há 5 min");
  assert.equal(queueTimeLabel(item({ status: "closed", lastMessageAt: null }), NOW), "há 10 min");
});

test("timeLabel: só a hora hoje; com o dia nos outros (horário de Brasília)", () => {
  assert.equal(timeLabel("2026-12-07T14:05:00Z", NOW), "11:05");
  assert.equal(timeLabel("2026-12-06T14:05:00Z", NOW), "06/12 11:05");
  // 02:30 UTC ainda é o dia anterior em Brasília.
  assert.equal(timeLabel("2026-12-07T02:30:00Z", NOW), "06/12 23:30");
  assert.equal(timeLabel("2025-11-30T14:05:00Z", NOW), "30/11/2025 11:05");
  assert.equal(timeLabel("nada", NOW), "");
});

test("eventLabel: quem fez o quê", () => {
  assert.equal(eventLabel(event("opened", 0, "Ana")), "Ana abriu a conversa");
  assert.equal(eventLabel(event("taken", 1)), "Bia pegou a conversa");
  assert.equal(eventLabel(event("released", 1)), "Bia devolveu a conversa à fila");
  assert.equal(eventLabel(event("closed", 1)), "Bia encerrou a conversa");
  assert.equal(eventLabel(event("reopened", 1, "Ana")), "Ana reabriu a conversa");
});

test("messageStatus: enviada, entregue e lida", () => {
  const marks = { userReceivedSeq: 5, userReadSeq: 3 };
  assert.equal(messageStatus(3, marks), "read");
  assert.equal(messageStatus(4, marks), "delivered");
  assert.equal(messageStatus(5, marks), "delivered");
  assert.equal(messageStatus(6, marks), "sent");
});

test("mergeMessages e lastSeq: sem repetir, na ordem, e a mais nova substitui", () => {
  const current = [message(1), message(2)];
  assert.equal(mergeMessages(current, []), current);
  const merged = mergeMessages(current, [message(4), message(2, { body: "novo" }), message(3)]);
  assert.deepEqual(merged.map((row) => row.seq), [1, 2, 3, 4]);
  assert.equal(merged[1].body, "novo");
  assert.equal(lastSeq(merged), 4);
  assert.equal(lastSeq([]), 0);
});

test("buildTimeline: cada evento logo depois da mensagem de posição afterSeq", () => {
  const entries = buildTimeline(
    [message(2), message(1), message(3)],
    [event("opened", 0, "Ana"), event("taken", 1), event("closed", 3), event("released", 1)],
  );
  assert.deepEqual(
    entries.map((entry) => (entry.type === "message" ? `m${entry.message.seq}` : entry.event.event)),
    ["opened", "m1", "taken", "released", "m2", "m3", "closed"],
  );
  assert.equal(new Set(entries.map((entry) => entry.key)).size, entries.length);
});

test("buildTimeline: sem mensagens mostra os eventos; trecho recente esconde os eventos de antes", () => {
  assert.deepEqual(buildTimeline([], [event("opened", 0)]).map((entry) => entry.type), ["event"]);
  const entries = buildTimeline([message(10), message(11)], [event("opened", 0), event("taken", 4), event("released", 9), event("taken", 10)]);
  assert.deepEqual(
    entries.map((entry) => (entry.type === "message" ? `m${entry.message.seq}` : entry.event.event)),
    ["released", "m10", "taken", "m11"],
  );
});

test("buildTimeline: mensagens em envio vão no fim e somem quando a central confirma", () => {
  const pending = [
    { id: "m2", kind: "text", body: "já chegou", createdAt: "", state: "sending" },
    { id: "p1", kind: "text", body: "indo", createdAt: "", state: "failed" },
  ];
  const entries = buildTimeline([message(1), message(2)], [event("closed", 2)], pending);
  assert.deepEqual(entries.map((entry) => entry.key), ["m1", "m2", entries[2].key, "p1"]);
  assert.equal(entries[2].type, "event");
  assert.equal(entries[3].type, "pending");
});

test("checkAttachment: tipo, tamanho e duração como no banco", () => {
  const MB = 1024 * 1024;
  assert.deepEqual(checkAttachment({ mime: "image/png", size: 10 * MB }), { ok: true, kind: "image", mime: "image/png" });
  assert.deepEqual(checkAttachment({ mime: "image/png", size: 10 * MB + 1 }), { ok: false, code: "FA595" });
  assert.deepEqual(checkAttachment({ mime: "image/gif", size: 10 }), { ok: false, code: "FA594" });
  assert.deepEqual(checkAttachment({ mime: "", size: 10 }), { ok: false, code: "FA594" });
  assert.deepEqual(checkAttachment({ mime: "image/png", size: 0 }), { ok: false, code: "FA594" });
  assert.deepEqual(checkAttachment({ mime: "Audio/WebM; codecs=opus", size: 5 }), { ok: true, kind: "audio", mime: "audio/webm" });
  assert.deepEqual(checkAttachment({ mime: "audio/mpeg", size: 5, durationSeconds: 300 }), { ok: true, kind: "audio", mime: "audio/mpeg" });
  assert.deepEqual(checkAttachment({ mime: "audio/mpeg", size: 5, durationSeconds: 301 }), { ok: false, code: "FA595" });
  assert.deepEqual(checkAttachment({ mime: "audio/wav", size: 5 }), { ok: false, code: "FA594" });
  assert.deepEqual(checkAttachment({ mime: "audio/x-m4a", size: 5 }), { ok: true, kind: "audio", mime: "audio/mp4" });
  assert.deepEqual(checkAttachment({ mime: "audio/mp3", size: 5 }), { ok: true, kind: "audio", mime: "audio/mpeg" });
  assert.deepEqual(checkAttachment({ mime: "video/mp4", size: 50 * MB }), { ok: true, kind: "video", mime: "video/mp4" });
  assert.deepEqual(checkAttachment({ mime: "video/quicktime", size: 50 * MB + 1 }), { ok: false, code: "FA595" });
  assert.deepEqual(checkAttachment({ mime: "video/x-matroska", size: 5 }), { ok: false, code: "FA594" });
});

test("textProblem: vazio ou acima de 4.000 caracteres (emoji conta um)", () => {
  assert.equal(textProblem("  \n "), "FA593");
  assert.equal(textProblem("oi"), null);
  assert.equal(textProblem("a".repeat(4000)), null);
  assert.equal(textProblem("a".repeat(4001)), "FA593");
  assert.equal(textProblem("😀".repeat(4000)), null);
});

test("durationLabel e conversationMode", () => {
  assert.equal(durationLabel(65), "1:05");
  assert.equal(durationLabel(0), "0:00");
  assert.equal(durationLabel(300), "5:00");
  assert.equal(conversationMode({ status: "waiting", mine: false }), "take");
  assert.equal(conversationMode({ status: "closed", mine: true }), "take");
  assert.equal(conversationMode({ status: "attending", mine: true }), "mine");
  assert.equal(conversationMode({ status: "attending", mine: false }), "other");
});

test("mergeConversation: sem novidade devolve a mesma; com novidade soma as mensagens e troca a situação", () => {
  const base = {
    id: "c1", status: "attending", userName: "Ana", groupName: "Sol", branches: ["Centro"], assignedName: "Bia", mine: true,
    userReceivedSeq: 1, userReadSeq: 0, messages: [message(1), message(2)], events: [event("opened", 0)],
  };
  assert.equal(mergeConversation(base, { ...base, messages: [] }), base);
  const read = mergeConversation(base, { ...base, userReadSeq: 2, messages: [] });
  assert.equal(read.userReadSeq, 2);
  assert.equal(read.messages, base.messages);
  const grown = mergeConversation(base, { ...base, status: "closed", messages: [message(3)], events: [event("opened", 0), event("closed", 3)] });
  assert.deepEqual(grown.messages.map((row) => row.seq), [1, 2, 3]);
  assert.equal(grown.status, "closed");
  assert.equal(grown.events.length, 2);
});
