import assert from "node:assert/strict";
import { test } from "node:test";
import { batchSummary, CENTRAL_LIMIT, confirmText, DOWN_LIMIT, readAnswer, runBatch } from "./resend-batch.ts";

const notes = (n) => Array.from({ length: n }, (_, i) => ({ id: `n${i}`, name: `NFC-e 1/${i}` }));
const ok = { status: "authorized" };
const down = { status: "unavailable", reason: "Sem resposta da Sefaz." };
const error = (code) => ({ error: { code, message: `Mensagem ${code}.` } });

async function run(answers, { stopAfter = Infinity } = {}) {
  let sent = 0;
  const seen = [];
  let inFlight = 0;
  const { results, end } = await runBatch(notes(answers.length), {
    send: async () => {
      inFlight += 1;
      assert.equal(inFlight, 1, "uma nota por vez");
      await Promise.resolve();
      inFlight -= 1;
      sent += 1;
      const answer = answers[sent - 1];
      if (answer instanceof Error) throw answer;
      return answer;
    },
    onResult: (r) => seen.push(r.outcome),
    shouldStop: () => sent >= stopAfter,
  });
  assert.deepEqual(seen, results.map((r) => r.outcome));
  return { sent, end, outcomes: seen, results };
}

test("passa por todas, uma por vez, e resume", async () => {
  const r = await run([ok, { status: "rejected", reason: "778 NCM inexistente" }, error("FA395"), error("FA943"), ok]);
  assert.equal(r.end, "done");
  assert.deepEqual(r.outcomes, ["authorized", "rejected", "skipped", "failed", "authorized"]);
  assert.match(r.results[1].text, /778 NCM inexistente/);
  assert.match(r.results[3].text, /FA943/);
  assert.equal(batchSummary(r.results, 5), "2 autorizadas, 1 recusada, 1 já em andamento, 1 com erro.");
});

test("para a pedido, depois da nota que estava no caminho", async () => {
  const r = await run([ok, ok, ok, ok], { stopAfter: 2 });
  assert.deepEqual([r.sent, r.end], [2, "stopped"]);
  assert.equal(batchSummary(r.results, 4), "2 autorizadas, 2 não enviadas.");
});

test("Sefaz fora: para depois de falhas seguidas, e uma resposta no meio zera a conta", async () => {
  const fallen = await run([ok, down, error("FA001"), new Error("rede"), ok, ok]);
  assert.deepEqual([fallen.sent, fallen.end], [1 + DOWN_LIMIT, "down"]);
  const mixed = await run([down, down, ok, down, down, { status: "rejected" }, down]);
  assert.deepEqual([mixed.sent, mixed.end], [7, "done"]);
  // Erro que nem chegou à Sefaz não conta nem zera.
  assert.equal((await run([down, error("FA943"), down, down, ok])).end, "down");
  // As últimas falharam: não sobrou nada para interromper.
  assert.equal((await run([down, down, down])).end, "done");
});

test("erro que vale para todas encerra na primeira", async () => {
  for (const code of ["FA523", "FA529", "FA009"]) {
    const r = await run([error(code), ok]);
    assert.deepEqual([r.sent, r.end], [1, "denied"], code);
  }
});

test("nunca passa do limite", async () => {
  const r = await run(Array.from({ length: CENTRAL_LIMIT + 5 }, () => ok));
  assert.equal(r.sent, CENTRAL_LIMIT);
});

test("sem resposta a tempo manda consultar; a pergunta avisa das recusadas", () => {
  assert.match(readAnswer(error("FA001")).text, /Consulte/);
  assert.equal(readAnswer(down).text, "Sem resposta da Sefaz.");
  assert.equal(readAnswer({ status: "canceled" }).outcome, "failed");
  // Situação que não permite (ou nota de outro ambiente): é erro daquela nota, com o motivo, e o lote segue.
  for (const code of ["FA753", "FA787"]) assert.deepEqual([readAnswer(error(code)).outcome, readAnswer(error(code)).denied], ["failed", false]);
  assert.doesNotMatch(confirmText(3, 0), /recusada/);
  assert.match(confirmText(3, 2), /2 já foram recusadas.*Pedir ao caixa/s);
});
