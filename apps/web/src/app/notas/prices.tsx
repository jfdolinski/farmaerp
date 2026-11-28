"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { dateTimeText, moneyText } from "./format";
import { applyPrices, PricesState } from "./prices-actions";

interface FamilyProduct {
  product_id: string;
  product_code: number;
  product_name: string;
  current_price: number | null;
  has_pmc: boolean;
}

interface PriceItem {
  item_number: number;
  product_id: string;
  product_code: number;
  product_name: string;
  entry_cost: number;
  previous_cost: number | null;
  current_price: number | null;
  margin_percent: number | null;
  margin_source: "product" | "current" | null;
  suggested_price: number | null;
  family: null | { id: string; name: string; products: FamilyProduct[] };
}

export interface PriceUpdate {
  posted: boolean;
  done: null | { applied: number; at: string; by: string };
  can_apply: boolean;
  items: PriceItem[];
}

const MARGIN_SOURCE: Record<string, string> = {
  product: "do cadastro",
  current: "do preço de hoje",
};

function parsePrice(raw: string): number | null {
  const text = raw.trim();
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,7}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : null;
}
const priceInput = (value: number | null) => (value === null ? "" : value.toFixed(2).replace(".", ","));
const costText = (value: number | null) =>
  value === null ? "—" : value.toLocaleString("pt-BR", { style: "currency", currency: "BRL", maximumFractionDigits: 4 });

/** Cor da linha: verde quando o preço baixa, vermelha quando sobe. */
function rowTone(current: number | null, next: number | null): React.CSSProperties | undefined {
  if (current === null || next === null || next === current) return undefined;
  return next < current ? { background: "var(--success-bg)" } : { background: "var(--danger-bg)" };
}

export function PricesSection({ invoiceId, update }: { invoiceId: string; update: PriceUpdate }) {
  const [state, action, pending] = useActionState<PricesState, FormData>(applyPrices, {});
  const [prices, setPrices] = useState<Record<string, string>>(() =>
    Object.fromEntries(update.items.map((item) => [item.product_id, priceInput(item.suggested_price ?? item.current_price)])),
  );
  const [chosen, setChosen] = useState<Record<string, boolean>>(() =>
    Object.fromEntries(update.items.map((item) => [item.product_id, item.suggested_price !== null && item.suggested_price !== item.current_price])),
  );
  const families = update.items.filter((item) => item.family);

  if (!update.posted) {
    return (
      <section className={styles.card}>
        <h2>Atualização de preços</h2>
        <p className={styles.hint}>A atualização de preços vem depois do lançamento da nota.</p>
      </section>
    );
  }
  return (
    <section className={styles.card}>
      <h2>Atualização de preços</h2>
      {update.done && (
        <p className={styles.success}>
          Preços atualizados por {update.done.by} em {dateTimeText(update.done.at)}: {update.done.applied}{" "}
          {update.done.applied === 1 ? "produto" : "produtos"}.
        </p>
      )}
      {update.items.length === 0 && (
        <p className={styles.hint}>Nenhum produto desta nota mudou de custo (os que têm PMC ficam de fora). Não há preço a atualizar.</p>
      )}
      {update.items.length > 0 && (
        <form action={action} className={styles.stack}>
          <input type="hidden" name="id" value={invoiceId} />
          <p className={styles.hint}>
            Só aparecem os produtos cujo custo da entrada ficou diferente do custo da filial; os que têm PMC ficam de fora. A sugestão é o
            custo da entrada com a margem (preço = custo ÷ (1 − margem)). Verde: o preço baixa; vermelho: sobe.
          </p>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Atualizar</th>
                  <th>Produto</th>
                  <th>Custo antes</th>
                  <th>Custo da entrada</th>
                  <th>Margem</th>
                  <th>Preço de hoje</th>
                  <th>Preço novo</th>
                  <th>Família de preço</th>
                </tr>
              </thead>
              <tbody>
                {update.items.map((item) => {
                  const next = parsePrice(prices[item.product_id] ?? "");
                  return (
                    <tr key={item.product_id} style={chosen[item.product_id] ? rowTone(item.current_price, next) : undefined}>
                      <td>
                        <input
                          type="checkbox"
                          name={`apply-${item.product_id}`}
                          checked={chosen[item.product_id] ?? false}
                          disabled={!update.can_apply}
                          aria-label={`Atualizar o preço de ${item.product_name}`}
                          onChange={(e) => setChosen({ ...chosen, [item.product_id]: e.target.checked })}
                        />
                      </td>
                      <td>
                        {item.product_code} · {item.product_name}
                      </td>
                      <td>{costText(item.previous_cost)}</td>
                      <td>{costText(item.entry_cost)}</td>
                      <td>
                        {item.margin_percent === null
                          ? "—"
                          : `${item.margin_percent.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}% ${MARGIN_SOURCE[item.margin_source ?? ""] ?? ""}`}
                      </td>
                      <td>{item.current_price === null ? "sem preço" : moneyText(item.current_price)}</td>
                      <td>
                        <input
                          name={`price-${item.product_id}`}
                          inputMode="decimal"
                          size={9}
                          value={prices[item.product_id] ?? ""}
                          disabled={!update.can_apply}
                          aria-label={`Preço novo de ${item.product_name}`}
                          onChange={(e) => setPrices({ ...prices, [item.product_id]: e.target.value })}
                        />
                        {item.suggested_price === null && <small>Sem margem para sugerir</small>}
                      </td>
                      <td>
                        {item.family ? (
                          <label className={styles.check}>
                            <input type="checkbox" name={`family-${item.product_id}`} defaultChecked disabled={!update.can_apply} />
                            {item.family.name} ({item.family.products.length})
                          </label>
                        ) : (
                          "—"
                        )}
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>

          {families.length > 0 && (
            <>
              <h3>Produtos relacionados pela família de preço</h3>
              <p className={styles.hint}>
                Com a família marcada na tabela de cima, estes produtos ganham o mesmo preço novo (menos os que têm PMC).
              </p>
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Família</th>
                      <th>Produto da nota</th>
                      <th>Relacionado</th>
                      <th>Preço de hoje</th>
                      <th>Fica com</th>
                    </tr>
                  </thead>
                  <tbody>
                    {families.flatMap((item) =>
                      item.family!.products.map((related) => {
                        const next = parsePrice(prices[item.product_id] ?? "");
                        return (
                          <tr key={`${item.product_id}-${related.product_id}`}>
                            <td>{item.family!.name}</td>
                            <td>{item.product_name}</td>
                            <td>
                              {related.product_code} · {related.product_name}
                            </td>
                            <td>{related.current_price === null ? "sem preço" : moneyText(related.current_price)}</td>
                            <td>{related.has_pmc ? "Tem PMC: não muda" : next === null ? "—" : moneyText(next)}</td>
                          </tr>
                        );
                      }),
                    )}
                  </tbody>
                </table>
              </div>
            </>
          )}

          {update.can_apply && (
            <div>
              <button type="submit" disabled={pending}>
                {pending ? "Atualizando..." : "Finalizar a atualização de preços"}
              </button>
            </div>
          )}
          {state.applied !== undefined && (
            <p className={styles.success}>
              {state.applied} {state.applied === 1 ? "preço atualizado" : "preços atualizados"}; o custo e a margem do cadastro foram
              atualizados na filial.
            </p>
          )}
          <ErrorNotice error={state.error} />
        </form>
      )}
    </section>
  );
}
