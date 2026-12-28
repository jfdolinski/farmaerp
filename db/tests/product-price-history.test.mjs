import { createHash, randomBytes, randomInt } from "node:crypto";
import { afterAll, beforeAll, describe, expect, it } from "vitest";
import {
  asUser,
  branchCnpj,
  closePools,
  createFixtures,
  ownerPool,
  postInvoice,
  randomRoot,
} from "./helpers.mjs";

// Histórico de preços do produto numa lista só: preço, margem, custo de referência, PMC, custo da
// compra e custo médio, com o valor de antes e o de depois; custos só para quem vê compras.

let a;
let viewer;

beforeAll(async () => {
  ({ a } = await createFixtures());
  // A loja referência é outra: as filiais 1 e 2 podem ter preço próprio.
  await ownerPool.query('SELECT app.apply_price_reference($1, $2)', [a.group.id, a.branchFree.id]);
  // Vê o produto, mas não as compras: não vê custo da compra nem custo médio.
  const {
    rows: [role],
  } = await ownerPool.query(
    `INSERT INTO role (economic_group_id, name) VALUES ($1, 'Só produtos') RETURNING *`,
    [a.group.id],
  );
  await ownerPool.query(
    `INSERT INTO role_permission (role_id, permission_id) SELECT $1, id FROM permission WHERE code = 'products.view'`,
    [role.id],
  );
  viewer = (
    await ownerPool.query(
      "INSERT INTO user_account (economic_group_id, name) VALUES ($1, $2) RETURNING *",
      [a.group.id, "Só vê produtos"],
    )
  ).rows[0];
  await ownerPool.query(
    "INSERT INTO user_branch (user_id, branch_id) VALUES ($1, $2)",
    [viewer.id, a.branch1.id],
  );
  await ownerPool.query(
    "INSERT INTO user_role (user_id, role_id, branch_id) VALUES ($1, $2, $3)",
    [viewer.id, role.id, a.branch1.id],
  );
});
afterAll(closePools);

function gtin() {
  let base = "";
  for (let i = 0; i < 12; i += 1) base += String(randomInt(10));
  const total = [...base]
    .reverse()
    .reduce((sum, c, i) => sum + Number(c) * (i % 2 === 0 ? 3 : 1), 0);
  return `${base}${(10 - (total % 10)) % 10}`;
}
function accessKey(emitter, number) {
  const base = `352611${emitter}55001${String(number).padStart(9, "0")}1${String(randomInt(10_000_000, 99_999_999))}`;
  let total = 0;
  let weight = 2;
  for (let i = base.length - 1; i >= 0; i -= 1) {
    total += (base.charCodeAt(i) - 48) * weight;
    weight = weight === 9 ? 2 : weight + 1;
  }
  const remainder = total % 11;
  return `${base}${remainder < 2 ? 0 : 11 - remainder}`;
}
const XML = "<nfeProc>conteúdo de teste</nfeProc>";
async function invoiceFor(client, barcode, quantity, value) {
  const emitterCnpj = branchCnpj(randomRoot(), 1);
  const number = randomInt(1, 999_999_999);
  const data = {
    accessKey: accessKey(emitterCnpj, number),
    series: 1,
    number,
    issuedAt: "2026-11-20T10:00:00-03:00",
    operationType: 1,
    purpose: 1,
    environment: 2,
    protocolNumber: "135260000000001",
    authorizedAt: "2026-11-20T10:00:05-03:00",
    destCnpj: a.branch1.cnpj,
    emitter: {
      cnpj: emitterCnpj,
      legalName: "DISTRIBUIDORA DO HISTORICO LTDA",
      state: "SP",
    },
    totals: { products: value, invoice: value },
    items: [
      {
        number: 1,
        supplierCode: `C-${randomBytes(3).toString("hex")}`,
        barcode,
        description: "ITEM",
        ncm: "30049099",
        cfop: "6102",
        unit: "CX",
        quantity,
        unitPrice: "1",
        productsValue: value,
        batches: [],
      },
    ],
  };
  const { rows } = await client.query(
    "SELECT app.import_purchase_invoice($1::jsonb, $2, $3, true) AS id",
    [JSON.stringify(data), XML, createHash("sha256").update(XML).digest("hex")],
  );
  return { id: rows[0].id, number };
}

describe("histórico de preços do produto", () => {
  it("junta todos os tipos com antes e depois; quem não vê compras não vê os custos", async () => {
    await asUser(a.admin.id, async (client) => {
      const barcode = gtin();
      const productId = (
        await client.query("SELECT app.create_product($1::jsonb) AS id", [
          JSON.stringify({
            displayName: `Produto ${randomBytes(4).toString("hex")}`,
            barcode,
          }),
        ])
      ).rows[0].id;
      await client.query("SELECT app.set_product_price($1, NULL, 10, $2)", [
        productId,
        "Primeiro preço",
      ]);
      await client.query("SELECT app.set_product_price($1, NULL, 12, $2)", [
        productId,
        "Reajuste",
      ]);
      await client.query("SELECT app.set_product_price($1, $2, 11, NULL)", [
        productId,
        a.branch1.id,
      ]);
      await client.query("SELECT app.set_product_price($1, $2, NULL, $3)", [
        productId,
        a.branch1.id,
        "Fim da promoção",
      ]);
      await client.query(
        "SELECT app.set_product_pricing($1, NULL, 30, 5, $2)",
        [productId, "Margem inicial"],
      );
      await client.query(
        "SELECT app.set_product_pricing($1, NULL, 35, 5, $2)",
        [productId, "Mais margem"],
      );
      await client.query("SELECT app.add_product_pmc($1, $2, NULL, 15)", [
        productId,
        "SP",
      ]);
      await client.query("SELECT app.add_product_pmc($1, $2, NULL, 16)", [
        productId,
        "SP",
      ]);
      const first = await invoiceFor(client, barcode, "10", "100.00");
      await postInvoice(client, first.id);
      const second = await invoiceFor(client, barcode, "30", "600.00");
      await postInvoice(client, second.id);
      await client.query("SELECT app.reverse_purchase_invoice($1, $2)", [
        second.id,
        "Nota errada",
      ]);
      // Devolução ao fornecedor também mexe no custo médio (aqui, sai pelo mesmo custo).
      const {
        rows: [firstItem],
      } = await client.query(
        "SELECT id FROM purchase_invoice_item WHERE invoice_id = $1",
        [first.id],
      );
      await client.query(
        "SELECT app.return_purchase_items($1, $2::jsonb, $3)",
        [
          first.id,
          JSON.stringify([{ itemId: firstItem.id, quantity: 2 }]),
          "Embalagem avariada",
        ],
      );

      const history = async (user, since = null) => {
        await client.query("SELECT set_config('app.user_id', $1, true)", [
          user.id,
        ]);
        return (
          await client.query(
            "SELECT * FROM app.product_price_history($1, $2)",
            [productId, since],
          )
        ).rows;
      };
      const rows = await history(a.admin);
      const of = (kind) =>
        rows
          .filter((row) => row.kind === kind)
          .map((row) => ({
            place: row.place,
            before: row.before_value,
            after: row.after_value,
            origin: row.origin,
          }));
      const branch = a.branch1.name;

      expect(of("price")).toEqual([
        {
          place: branch,
          before: "11.00",
          after: "12.00",
          origin: "FIM DA PROMOÇÃO",
        },
        { place: branch, before: "12.00", after: "11.00", origin: null },
        {
          place: "Todas as filiais",
          before: "10.00",
          after: "12.00",
          origin: "REAJUSTE",
        },
        {
          place: "Todas as filiais",
          before: null,
          after: "10.00",
          origin: "PRIMEIRO PREÇO",
        },
      ]);
      // O custo de referência não mudou na segunda vez: só a margem aparece.
      expect(of("margin").map((r) => [r.before, r.after, r.origin])).toEqual([
        ["30.00", "35.00", "MAIS MARGEM"],
        [null, "30.00", "MARGEM INICIAL"],
      ]);
      expect(of("reference_cost").map((r) => [r.before, r.after])).toEqual([
        [null, "5.000000"],
      ]);
      expect(
        of("pmc").map((r) => [r.place, r.before, r.after, r.origin]),
      ).toEqual([
        ["SP", "15.00", "16.00", "Digitado"],
        ["SP", null, "15.00", "Digitado"],
      ]);
      expect(
        of("purchase_cost").map((r) => [r.place, r.before, r.after, r.origin]),
      ).toEqual([
        [
          branch,
          "10.000000",
          "20.000000",
          `Nota ${second.number} — DISTRIBUIDORA DO HISTORICO LTDA`,
        ],
        [
          branch,
          null,
          "10.000000",
          `Nota ${first.number} — DISTRIBUIDORA DO HISTORICO LTDA`,
        ],
      ]);
      expect(
        of("average_cost").map((r) => [r.before, r.after, r.origin]),
      ).toEqual([
        [
          "10.000000",
          "10.000000",
          `Devolução ao fornecedor da nota ${first.number}`,
        ],
        ["17.500000", "10.000000", `Estorno da nota ${second.number}`],
        ["10.000000", "17.500000", `Entrada da nota ${second.number}`],
        [null, "10.000000", `Entrada da nota ${first.number}`],
      ]);
      // Do mais novo para o mais antigo.
      const times = rows.map((row) => new Date(row.occurred_at).getTime());
      expect([...times].sort((x, y) => y - x)).toEqual(times);

      const limited = await history(viewer);
      expect(
        limited.some(
          (row) => row.kind === "purchase_cost" || row.kind === "average_cost",
        ),
      ).toBe(false);
      expect(limited.filter((row) => row.kind === "price")).toHaveLength(4);

      // Só a partir de uma data: nada do passado.
      expect(await history(a.admin, new Date(Date.now() + 86_400_000))).toEqual(
        [],
      );
    });
  });
});
