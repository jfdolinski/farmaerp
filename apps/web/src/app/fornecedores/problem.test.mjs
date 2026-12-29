import assert from "node:assert/strict";
import { test } from "node:test";
import { documentProblem, supplierProblem } from "./problem.ts";

const data = (more = {}) => ({
  legalName: "PESSOA TESTE", stateRegistration: "", phone: "", email: "", postalCode: "", cityCode: "", state: "PR", ...more,
});

test("o documento combina com o tipo escolhido", () => {
  assert.equal(documentProblem("individual", "111.444.777-35"), null);
  assert.equal(documentProblem("company", "11.222.333/0001-81"), null);
  assert.equal(documentProblem("company", "12.ABC.345/01DE-35"), null);
  assert.match(documentProblem("individual", "11.222.333/0001-81").action, /Pessoa jurídica/);
  assert.match(documentProblem("company", "111.444.777-35").action, /Pessoa física/);
});

test("aponta o campo que o banco recusou", () => {
  // O caso real: a sigla do estado digitada na inscrição estadual.
  const registration = supplierProblem(data({ stateRegistration: "PR" }));
  assert.equal(registration.field, "stateRegistration");
  assert.match(registration.message, /estado PR/);
  assert.equal(supplierProblem(data({ stateRegistration: "110042490114", state: "" })).field, "state");
  assert.equal(supplierProblem(data({ legalName: " " })).field, "legalName");
  assert.equal(supplierProblem(data({ phone: "1234" })).field, "phone");
  assert.equal(supplierProblem(data({ email: "compras@" })).field, "email");
  assert.equal(supplierProblem(data({ postalCode: "83280" })).field, "postalCode");
  assert.equal(supplierProblem(data({ cityCode: "123" })).field, "cityCode");
});

test("com os campos certos, não acusa nenhum", () => {
  assert.equal(supplierProblem(data({ phone: "(41) 99999-0000", email: "a@b.com", postalCode: "83280-000", cityCode: "4109609" })), null);
});
