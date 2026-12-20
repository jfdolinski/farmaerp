import assert from "node:assert/strict";
import { test } from "node:test";
import { comparison, presets } from "./format.ts";

const preset = (today, id) => {
  const found = presets(today).find((p) => p.id === id);
  return [found.from, found.to];
};

test("atalhos: ontem, semana passada (segunda a domingo) e mês passado", () => {
  // 20/12/2026 é domingo: a semana passada é a de 07 a 13.
  assert.deepEqual(preset("2026-12-20", "ontem"), ["2026-12-19", "2026-12-19"]);
  assert.deepEqual(preset("2026-12-20", "semana-passada"), ["2026-12-07", "2026-12-13"]);
  // Segunda e quarta: a semana passada termina no domingo anterior.
  assert.deepEqual(preset("2026-12-21", "semana-passada"), ["2026-12-14", "2026-12-20"]);
  assert.deepEqual(preset("2026-12-23", "semana-passada"), ["2026-12-14", "2026-12-20"]);
  assert.deepEqual(preset("2026-12-20", "mes-passado"), ["2026-11-01", "2026-11-30"]);
  // Virada do ano.
  assert.deepEqual(preset("2027-01-01", "ontem"), ["2026-12-31", "2026-12-31"]);
  assert.deepEqual(preset("2027-01-01", "mes-passado"), ["2026-12-01", "2026-12-31"]);
});

test("comparação do endereço: sem escolha, mesmo dia da semana até a mesma hora", () => {
  assert.deepEqual(comparison({}), { compare: "weekday", cut: true });
  assert.deepEqual(comparison({ comp: "util", hora: "0" }), { compare: "business_day", cut: false });
  assert.deepEqual(comparison({ comp: "ano" }), { compare: "year", cut: true });
  assert.deepEqual(comparison({ comp: "dia" }), { compare: "month_day", cut: true });
  assert.deepEqual(comparison({ comp: "anterior" }), { compare: "previous", cut: true });
  assert.deepEqual(comparison({ comp: "outra" }), { compare: "weekday", cut: true });
});
