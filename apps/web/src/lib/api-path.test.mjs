import assert from "node:assert/strict";
import { test } from "node:test";
import { isSafeApiPath } from "./api-path.ts";

test("caminhos montados pela retaguarda passam", () => {
  for (const good of [
    "/admin/terminals",
    "/admin/terminals/019a0000-0000-7000-8000-000000000001/approve",
    "/admin/label-invoices?branchId=019a0000-0000-7000-8000-000000000001",
    "/admin/products?q=dipirona%20500&page=2",
    "/admin/label-images?name=Logo%20da%20loja%3F",
    "/platform/imports?groupId=abc&x=a%2Fb",
    "/auth/me",
  ]) assert.equal(isSafeApiPath(good), true, good);
});

test("id de formulário que mudaria a rota ou os parâmetros é recusado", () => {
  for (const bad of [
    "/admin/terminals/../../platform/tenants/approve",
    "/admin/terminals/./approve",
    "/admin/terminals//approve",
    "/admin/terminals/x?y=1/approve?z=2",
    "/admin/terminals/x#/approve",
    "/admin/terminals/x\\..\\y",
    "/admin/terminals/%2e%2e/x",
    "/admin/terminals/a%2Fb/approve",
    "/admin/terminals/a%5Cb",
    "/admin/terminals/a b",
    "/admin/terminals/a\tb",
    "/admin/terminals/a\nb",
    "admin/terminals",
    "//outro.site/x",
    "http://outro.site/x",
    "",
    undefined,
    null,
  ]) assert.equal(isSafeApiPath(bad), false, String(bad));
});
