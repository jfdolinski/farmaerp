import assert from "node:assert/strict";
import { test } from "node:test";
import { pdvAccessCode, safeNextPath, sessionCookieOptions } from "./session-cookie.ts";

test("código do atalho do PDV: só o formato que a API gera é aceito", () => {
  const code = "aB3_-".repeat(8) + "xYz";
  assert.equal(code.length, 43);
  assert.equal(pdvAccessCode(`#${code}`), code);
  assert.equal(pdvAccessCode(code), code);
  for (const bad of ["", "#", `#${code}x`, `#${code.slice(1)}`, `#${code.slice(0, 42)}/`, `#${code}&next=//outro.site`, undefined, null, 12]) {
    assert.equal(pdvAccessCode(bad), null);
  }
});

test("cookie da sessão: fora do alcance de scripts e, em produção, só por HTTPS", () => {
  assert.deepEqual(sessionCookieOptions({ NODE_ENV: "production" }), {
    httpOnly: true, secure: true, sameSite: "lax", path: "/", maxAge: 43200,
  });
  assert.equal(sessionCookieOptions({ NODE_ENV: "production", APP_ENV: "development" }).secure, false);
  assert.equal(sessionCookieOptions({ NODE_ENV: "development" }).secure, false);
});

test("depois do login, só caminhos internos", () => {
  assert.equal(safeNextPath("/vendas"), "/vendas");
  for (const bad of ["//outro.site", "/\\outro.site", "https://outro.site", undefined]) assert.equal(safeNextPath(bad), "/terminais");
});
