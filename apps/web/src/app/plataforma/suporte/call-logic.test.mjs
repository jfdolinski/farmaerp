import assert from "node:assert/strict";
import { test } from "node:test";
import {
  callPhase, callSeconds, callerName, CONNECT_TIMEOUT_MS, currentCallAction, decodeCandidate, encodeCandidate, endNotice,
  incomingLabel, isOpen, kindLabel, MAX_SIGNAL, mediaConstraints, newNegotiation, onCallUpdate, pollFailure, signalFits,
  startLabel, statusLabel,
} from "./call-logic.ts";

const call = (overrides = {}) => ({
  id: "k1", conversationId: "c1", kind: "audio", status: "ringing", fromSupport: true, userName: "Ana", agentName: "Bia",
  startedAt: "2026-12-07T15:00:00Z", answeredAt: null, endedAt: null, ...overrides,
});
const candidate = (seq, mid = "0") => ({
  seq, kind: "candidate", payload: JSON.stringify({ candidate: `candidate:${seq} 1 udp 1 10.0.0.1 5000 typ host`, sdpMid: mid, sdpMLineIndex: 0 }),
});
const types = (steps) => steps.map((step) => step.type);

test("isOpen e callPhase: tocando, conectando, conectada e terminada", () => {
  assert.equal(isOpen("ringing"), true);
  assert.equal(isOpen("active"), true);
  for (const status of ["ended", "declined", "missed", "canceled"]) assert.equal(isOpen(status), false);
  assert.equal(callPhase(call(), false), "outgoing");
  assert.equal(callPhase(call({ fromSupport: false }), false), "incoming");
  assert.equal(callPhase(call({ status: "active" }), false), "connecting");
  assert.equal(callPhase(call({ status: "active" }), true), "connected");
  assert.equal(callPhase(call({ status: "missed" }), true), null);
});

test("mediaConstraints: áudio só com microfone; vídeo com microfone e câmera", () => {
  assert.deepEqual(mediaConstraints("audio"), { audio: true, video: false });
  assert.deepEqual(mediaConstraints("video"), { audio: true, video: true });
});

test("encodeCandidate: formato combinado com o app; fim da lista e recado grande demais não vão", () => {
  assert.equal(
    encodeCandidate({ candidate: "candidate:1", sdpMid: "0", sdpMLineIndex: 0, usernameFragment: "x" }),
    '{"candidate":"candidate:1","sdpMid":"0","sdpMLineIndex":0}',
  );
  assert.equal(encodeCandidate({ candidate: "candidate:1" }), '{"candidate":"candidate:1","sdpMid":null,"sdpMLineIndex":null}');
  assert.equal(encodeCandidate({ candidate: "" }), null);
  assert.equal(encodeCandidate({ candidate: null }), null);
  assert.equal(encodeCandidate({ candidate: "x".repeat(MAX_SIGNAL), sdpMid: "0" }), null);
});

test("decodeCandidate: lê o que o app manda e recusa o que não dá para usar", () => {
  assert.deepEqual(decodeCandidate('{"candidate":"candidate:1","sdpMid":"audio","sdpMLineIndex":1}'), {
    candidate: "candidate:1", sdpMid: "audio", sdpMLineIndex: 1,
  });
  assert.deepEqual(decodeCandidate('{"candidate":"candidate:1","sdpMid":"0"}'), { candidate: "candidate:1", sdpMid: "0", sdpMLineIndex: null });
  assert.deepEqual(decodeCandidate('{"candidate":"candidate:1","sdpMid":null,"sdpMLineIndex":0}'), {
    candidate: "candidate:1", sdpMid: null, sdpMLineIndex: 0,
  });
  for (const bad of ["", "não é json", "null", "[]", '"texto"', '{"candidate":""}', '{"candidate":5,"sdpMid":"0"}', '{"candidate":"c"}', '{"candidate":"c","sdpMLineIndex":-1}']) {
    assert.equal(decodeCandidate(bad), null, bad);
  }
  const round = { candidate: "candidate:9", sdpMid: "1", sdpMLineIndex: 1 };
  assert.deepEqual(decodeCandidate(encodeCandidate(round)), round);
});

test("signalFits: vazio e acima de 20.000 caracteres não cabem", () => {
  assert.equal(signalFits(""), false);
  assert.equal(signalFits("v=0"), true);
  assert.equal(signalFits("x".repeat(MAX_SIGNAL)), true);
  assert.equal(signalFits("x".repeat(MAX_SIGNAL + 1)), false);
});

test("onCallUpdate: tocando não faz nada; quem ligou só faz a oferta com a chamada atendida, e uma vez só", () => {
  const start = newNegotiation();
  const ringing = onCallUpdate(start, { call: call(), signals: [] }, true);
  assert.deepEqual(ringing.steps, []);
  assert.equal(ringing.state, start);

  const active = onCallUpdate(start, { call: call({ status: "active" }), signals: [] }, true);
  assert.deepEqual(types(active.steps), ["watch", "offer"]);
  assert.deepEqual(start, newNegotiation(), "a situação anterior não muda");
  const again = onCallUpdate(active.state, { call: call({ status: "active" }), signals: [] }, true);
  assert.deepEqual(again.steps, []);
});

test("onCallUpdate: quem ligou aplica a resposta, depois os caminhos que esperavam, e ignora oferta e repetição", () => {
  const active = call({ status: "active" });
  let { state } = onCallUpdate(newNegotiation(), { call: active, signals: [] }, true);
  let result = onCallUpdate(state, { call: active, signals: [candidate(1), { seq: 2, kind: "offer", payload: "sdp-errado" }, candidate(3)] }, true);
  assert.deepEqual(result.steps, []);
  assert.equal(result.state.queued.length, 2);
  assert.equal(result.state.lastSeq, 3);
  state = result.state;

  result = onCallUpdate(state, { call: active, signals: [candidate(5), { seq: 4, kind: "answer", payload: "sdp-resposta" }] }, true);
  assert.deepEqual(types(result.steps), ["remote", "candidate", "candidate", "candidate"]);
  assert.equal(result.steps[0].sdp, "sdp-resposta");
  assert.deepEqual(result.steps.slice(1).map((step) => step.candidate.candidate.split(" ")[0]), ["candidate:1", "candidate:3", "candidate:5"]);
  assert.deepEqual(result.state.queued, []);
  assert.equal(result.state.lastSeq, 5);
  state = result.state;

  // Recados já vistos e uma segunda resposta não refazem nada.
  result = onCallUpdate(state, { call: active, signals: [candidate(5), { seq: 6, kind: "answer", payload: "outra" }, candidate(7)] }, true);
  assert.deepEqual(types(result.steps), ["candidate"]);
  assert.equal(result.state.lastSeq, 7);
});

test("onCallUpdate: quem atendeu espera a oferta, responde e não faz oferta", () => {
  const active = call({ status: "active", fromSupport: false });
  let result = onCallUpdate(newNegotiation(), { call: active, signals: [candidate(1)] }, true);
  assert.deepEqual(types(result.steps), ["watch"]);
  result = onCallUpdate(result.state, { call: active, signals: [{ seq: 2, kind: "offer", payload: "sdp-oferta" }, candidate(3)] }, true);
  assert.deepEqual(result.steps.map((step) => step.type), ["answer", "candidate", "candidate"]);
  assert.equal(result.steps[0].sdp, "sdp-oferta");
  assert.equal(result.state.offerMade, false);
  // Resposta (do próprio papel) e oferta vazia são ignoradas.
  const odd = onCallUpdate(newNegotiation(), { call: active, signals: [{ seq: 1, kind: "answer", payload: "x" }, { seq: 2, kind: "offer", payload: "" }] }, true);
  assert.deepEqual(types(odd.steps), ["watch"]);
  assert.equal(odd.state.remoteSet, false);
});

test("onCallUpdate: sem microfone e servidores prontos, os recados ficam para a consulta seguinte", () => {
  const active = call({ status: "active", fromSupport: false });
  const start = newNegotiation();
  const early = onCallUpdate(start, { call: active, signals: [{ seq: 1, kind: "offer", payload: "sdp" }] }, false);
  assert.deepEqual(early.steps, []);
  assert.equal(early.state.lastSeq, 0);
  const later = onCallUpdate(early.state, { call: active, signals: [{ seq: 1, kind: "offer", payload: "sdp" }] }, true);
  assert.deepEqual(types(later.steps), ["watch", "answer"]);
});

test("onCallUpdate: caminho de rede ilegível é pulado sem travar os outros", () => {
  const active = call({ status: "active" });
  const { state } = onCallUpdate(newNegotiation(), { call: active, signals: [{ seq: 1, kind: "answer", payload: "sdp" }] }, true);
  const result = onCallUpdate(state, { call: active, signals: [{ seq: 2, kind: "candidate", payload: "{" }, candidate(3)] }, true);
  assert.deepEqual(types(result.steps), ["candidate"]);
  assert.equal(result.state.lastSeq, 3);
});

test("onCallUpdate: chamada terminada fecha com o aviso, mesmo sem estar pronta", () => {
  const cases = [
    [{ status: "ended" }, "Chamada encerrada"],
    [{ status: "missed" }, "Ana não atendeu"],
    [{ status: "declined" }, "Ana recusou a chamada"],
    [{ status: "canceled" }, "Chamada encerrada"],
    [{ status: "missed", fromSupport: false }, "Chamada perdida de Ana"],
    [{ status: "canceled", fromSupport: false }, "Ana desistiu da chamada"],
    [{ status: "declined", fromSupport: false }, null],
    [{ status: "ended", fromSupport: false }, "Chamada encerrada"],
  ];
  for (const [overrides, notice] of cases) {
    const result = onCallUpdate(newNegotiation(), { call: call(overrides), signals: [candidate(1)] }, false);
    assert.deepEqual(result.steps, [{ type: "finish", notice }]);
    assert.equal(endNotice(call(overrides)), notice);
  }
  assert.equal(endNotice(call({ status: "missed", userName: null })), "A pessoa não atendeu");
});

test("pollFailure: falha passageira espera até 30 s; depois desiste; erro definitivo aparece na hora", () => {
  assert.equal(pollFailure({ code: "FA001" }, 0), "wait");
  assert.equal(pollFailure({ code: "FA001" }, CONNECT_TIMEOUT_MS - 1), "wait");
  assert.equal(pollFailure({ code: "FA001" }, CONNECT_TIMEOUT_MS), "lost");
  assert.equal(pollFailure({ code: "FA900", retryable: true }, 1000), "wait");
  assert.equal(pollFailure({ code: "FA006", retryable: false }, 0), "stop");
  assert.equal(pollFailure({ code: "FA006" }, 0), "stop");
});

test("currentCallAction: toca a chamada da pessoa; a que já anda em outra janela só é avisada", () => {
  assert.equal(currentCallAction(null), "none");
  assert.equal(currentCallAction(call({ fromSupport: false })), "ring");
  assert.equal(currentCallAction(call({ fromSupport: false }), ["k1"]), "none");
  assert.equal(currentCallAction(call({ fromSupport: false }), ["outra"]), "ring");
  assert.equal(currentCallAction(call()), "elsewhere");
  assert.equal(currentCallAction(call({ status: "active", fromSupport: false })), "elsewhere");
  assert.equal(currentCallAction(call({ status: "active" }), ["k1"]), "none");
  assert.equal(currentCallAction(call({ status: "ended" })), "none");
});

test("rótulos: quem liga, tipo da chamada, situação e botões", () => {
  assert.equal(kindLabel("audio"), "áudio");
  assert.equal(kindLabel("video"), "vídeo");
  assert.equal(callerName({ userName: " Ana " }), "Ana");
  assert.equal(callerName({ userName: null }), "A pessoa");
  assert.equal(incomingLabel(call()), "Ana está ligando (áudio)");
  assert.equal(incomingLabel(call({ kind: "video", userName: "" })), "A pessoa está ligando (vídeo)");
  assert.equal(statusLabel("outgoing", "0:00"), "Chamando…");
  assert.equal(statusLabel("connecting", "0:00"), "Conectando…");
  assert.equal(statusLabel("connected", "2:05"), "2:05");
  assert.equal(statusLabel("incoming", "0:00"), "Chamada recebida");
  assert.equal(startLabel("audio", "Ana"), "Ligar por áudio para Ana");
  assert.equal(startLabel("video", null), "Ligar por vídeo para a pessoa");
});

test("callSeconds: segundos inteiros desde a conexão, nunca negativos", () => {
  assert.equal(callSeconds(null, 5000), 0);
  assert.equal(callSeconds(1000, 1000), 0);
  assert.equal(callSeconds(1000, 126_999), 125);
  assert.equal(callSeconds(5000, 1000), 0);
});
