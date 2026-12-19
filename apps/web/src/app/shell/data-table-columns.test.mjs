import assert from "node:assert/strict";
import { test } from "node:test";
import { dateColumn, numberColumn, textColumn } from "./data-table-columns.ts";

test("texto: vazio fica em branco e ordena como texto", () => {
  const column = textColumn("name", "Nome", (row) => row.name);
  assert.equal(column.text({ name: null }), "");
  assert.equal(column.sort({ name: "ANA" }), "ANA");
  assert.equal(textColumn("x", "X", () => "a", { hidden: true }).hidden, true);
});

test("número: aceita texto do banco, formata e ordena pelo valor", () => {
  const column = numberColumn("total", "Total", (row) => row.total, (value) => `R$ ${value.toFixed(2)}`);
  assert.equal(column.numeric, true);
  assert.equal(column.text({ total: "10.5" }), "R$ 10.50");
  assert.equal(column.sort({ total: "10.5" }), 10.5);
  assert.equal(column.text({ total: null }), "");
  assert.equal(column.sort({ total: null }), 0);
  assert.equal(numberColumn("n", "N", (row) => row.n).text({ n: 1234 }), "1.234");
});

test("data: mostra formatada e ordena pelo ISO", () => {
  const column = dateColumn("day", "Dia", (row) => row.day, (iso) => iso.split("-").reverse().join("/"));
  assert.equal(column.text({ day: "2026-12-19" }), "19/12/2026");
  assert.equal(column.sort({ day: "2026-12-19" }), "2026-12-19");
  assert.equal(column.text({ day: null }), "");
});
