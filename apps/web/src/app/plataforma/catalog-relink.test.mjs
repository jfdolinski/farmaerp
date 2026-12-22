import assert from "node:assert/strict";
import { test } from "node:test";
import { ALL_GROUPS, relinkConfirmText, relinkFailureText, relinkRunningText, relinkSummary } from "./catalog-relink.ts";

const groups = [
  { group_id: "g1", name: "CENTRAL FARMA", products: 120, linked: 100 },
  { group_id: "g2", name: "FARMA SUL", products: 10, linked: 1 },
];

test("a confirmação diz quem, quantos vínculos saem e o que acontece com quem não voltar", () => {
  const one = relinkConfirmText("g1", groups);
  assert.match(one, /o cliente CENTRAL FARMA\?/);
  assert.match(one, /hoje 100 produtos vinculados/);
  assert.match(one, /ficam sem tributação e não podem ser vendidos até alguém vincular à mão/);
  const all = relinkConfirmText(ALL_GROUPS, groups);
  assert.match(all, /todos os clientes \(2 clientes\)/);
  assert.match(all, /hoje 101 produtos vinculados/);
});

test("o resumo soma tudo e avisa quem não tem chave", () => {
  const text = relinkSummary({
    results: [
      { groupId: "g1", name: "CENTRAL FARMA", unlinked: 100, relinked: 90, withoutCatalog: 30, hasKey: true },
      { groupId: "g2", name: "FARMA SUL", unlinked: 1, relinked: 0, withoutCatalog: 10, hasKey: false },
    ],
  });
  assert.equal(
    text,
    "101 vínculos retirados, 90 produtos vinculados de novo, 40 produtos ficaram sem Catálogo. Sem chave do Catálogo, nada foi vinculado de novo em: FARMA SUL.",
  );
  assert.equal(
    relinkSummary({ results: [{ groupId: "g1", name: "X", unlinked: 1, relinked: 1, withoutCatalog: 0, hasKey: true }] }),
    "1 vínculo retirado, 1 produto vinculado de novo, 0 produtos ficaram sem Catálogo.",
  );
});

test("andamento: conta os clientes prontos e diz onde não deu certo", () => {
  const progress = { running: true, startedAt: "", finishedAt: null, total: 3, failed: ["FARMA SUL"], results: [] };
  assert.match(relinkRunningText(progress), /1 de 3 clientes prontos/);
  assert.doesNotMatch(relinkRunningText({ ...progress, total: 1 }), /clientes/);
  assert.match(relinkFailureText(progress), /Não deu certo em: FARMA SUL\. Nada mudou/);
  assert.equal(relinkFailureText({ ...progress, failed: [] }), "");
});
