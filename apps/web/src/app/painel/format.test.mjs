import assert from "node:assert/strict";
import { test } from "node:test";
import { comparison, effectTone, presets, share, signedPercent, waitText, weatherText, workedText } from "./format.ts";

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

test("clima do dia em texto", () => {
  assert.equal(weatherText({ rain_mm: 12.4, temp_min: 16.6, temp_avg: 20, temp_max: 27.5 }), "chuva de 12,4 mm, 17° a 28°");
  assert.equal(weatherText({ rain_mm: 0, temp_min: null, temp_avg: 21.2, temp_max: 30 }), "sem chuva, máxima de 30°");
  assert.equal(weatherText({ rain_mm: null, temp_min: null, temp_avg: 18.5, temp_max: null }), "média de 19°");
  assert.equal(weatherText({ rain_mm: null, temp_min: null, temp_avg: null, temp_max: null }), "sem medida");
});

test("efeito do clima em % com sinal e tom", () => {
  assert.equal(signedPercent(12.5), "+12,5%");
  assert.equal(signedPercent(-20), "-20,0%");
  assert.equal(signedPercent(0), "0,0%");
  assert.equal(signedPercent(null), "—");
  assert.equal(effectTone(12), "good");
  assert.equal(effectTone(-12), "bad");
  assert.equal(effectTone(4.9), "flat");
  assert.equal(effectTone(null), "flat");
});

test("movimento da loja: parte do total, espera e tempo contado", () => {
  assert.deepEqual([share(1, 3), share(0, 5), share(0, 0)], [33.3, 0, null]);
  assert.deepEqual([waitText(null), waitText(9), waitText(65), waitText(119.6)], ["—", "9 s", "1 min 05 s", "2 min 00 s"]);
  assert.deepEqual([workedText(59), workedText(600), workedText(12_000)], ["0 min", "10 min", "3 h 20 min"]);
});
