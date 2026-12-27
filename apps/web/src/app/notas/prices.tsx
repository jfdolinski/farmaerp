"use client";

import { type KeyboardEvent, useActionState, useMemo, useState } from "react";
import type { ApiResult } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { CompetitorResult, CompetitorTable } from "../produtos/competitor-prices";
import { marginFromMarkup, markupFromMargin, markupFromPrice, priceFromMarkup } from "../produtos/markup";
import { UsesPmcToggle } from "../produtos/uses-pmc";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { type DecimalPlaces, formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import styles from "../terminais/page.module.css";
import { dateTimeText, dayText, moneyText, percentText } from "./format";
import { cancelPriceSchedule, decidePrices, PricesState } from "./prices-actions";
import { type PriceFamilies, type PriceItemData, relatedFamilies, withFamilies } from "./price-family";

interface PriceException {
  branch_id: string;
  branch_name: string;
  price: number;
}

interface FamilyProduct {
  product_id: string;
  product_code: number;
  product_name: string;
  current_price: number | null;
  network_price: number | null;
  exceptions: PriceException[];
  has_pmc: boolean;
}

/** Regra de desconto (tela Descontos) que pegava o produto na filial da nota, na data da entrada. */
interface Promotion {
  id: string;
  name: string;
  kind: "product" | "promotion" | "buy_x_pay_y" | "quantity";
  percent: number | null;
  promo_price: number | null;
  buy_quantity: number | null;
  pay_quantity: number | null;
  min_quantity: number | null;
  valid_from: string;
  valid_to: string | null;
  branch_only: boolean;
}

interface Decision {
  status: "applied" | "discarded" | "scheduled" | "failed";
  price: number | null;
  margin_percent: number | null;
  scheduled_for: string | null;
  message: string | null;
  at: string;
  by: string | null;
}

export interface PriceItem {
  item_number: number;
  product_id: string;
  product_code: number;
  product_name: string;
  entry_cost: number;
  previous_cost: number | null;
  current_price: number | null;
  network_price: number | null;
  exceptions: PriceException[];
  margin_percent: number | null;
  margin_source: "product" | "current" | null;
  suggested_price: number | null;
  pmc: number | null;
  factory_price: number | null;
  uses_pmc: boolean;
  /** O que veio na nota: nome no XML, código de barras, código no fornecedor e fracionamento da entrada. */
  xml_name: string;
  barcode: string | null;
  supplier_code: string;
  fraction: number | null;
  entered_at: string;
  promotions: Promotion[];
  decision: Decision | null;
  /** Intervalo de alteração de preço da estrutura. */
  price_range?: { min: number; max: number; category: string } | null;
  /** Sem decisão e dentro do intervalo, ou sem diferença de preço: fica recolhido, com o preço de hoje. */
  in_range?: boolean;
  /** Os outros produtos da família de preço (sem o da linha), montados na tela a partir de `families`. */
  family: null | { id: string; name: string; key: string; products: FamilyProduct[] };
  /** Na tela de pendências: a nota de onde veio. */
  invoice_id?: string;
  invoice_number?: number;
  invoice_series?: number;
  issued_at?: string;
  supplier_name?: string;
  branch_name?: string;
}

export interface PriceUpdate {
  posted: boolean;
  done: null | { applied: number; at: string; by: string };
  can_apply: boolean;
  today: string;
  applied: number;
  discarded: number;
  items: PriceItemData[];
  families?: PriceFamilies;
}

const MARGIN_SOURCE: Record<string, string> = {
  product: "do cadastro",
  current: "do preço de hoje",
};

/** Número digitado (1.234,56 ou 1234.56); vazio ou inválido dá null. */
function parseNumber(raw: string): number | null {
  const text = raw.trim();
  if (text === "") return null;
  const normalized = text.includes(",") ? text.replace(/\./g, "").replace(",", ".") : text;
  return /^\d{1,7}(\.\d{1,2})?$/.test(normalized) ? Number(normalized) : null;
}
const fieldText = (value: number | null) => (value === null ? "" : value.toFixed(2).replace(".", ","));
const costText = (value: number | null) =>
  value === null ? "—" : value.toLocaleString("pt-BR", { style: "currency", currency: "BRL", maximumFractionDigits: 4 });
/** Mesma conta do cadastro do produto: preço = custo ÷ (1 − margem). */
const priceFor = (cost: number, margin: number) => Math.round((cost / (1 - margin / 100)) * 100) / 100;
const marginFor = (cost: number, price: number) => Math.round((1 - cost / price) * 10000) / 100;

/** Cor da linha, marcada ou não: vermelha quando o preço novo sobe sobre o da rede hoje, azul quando baixa. */
function rowTone(current: number | null, next: number | null): "up" | "down" | undefined {
  if (current === null || next === null || next === current) return undefined;
  return next < current ? "down" : "up";
}

/** Valor da alteração em reais: preço novo menos o da rede hoje; vazio sem preço hoje. */
function changeValue(current: number | null, next: number | null): number | null {
  if (current === null || next === null) return null;
  return Math.round((next - current) * 100) / 100;
}
const signedMoney = (value: number) => `${value > 0 ? "+" : ""}${moneyText(value)}`;

/** Variação do preço novo sobre o da rede hoje, em %; vazia sem preço hoje. */
function variation(current: number | null, next: number | null): number | null {
  if (current === null || current <= 0 || next === null) return null;
  return Math.round(((next - current) / current) * 10000) / 100;
}

const fractionText = (value: number | null) =>
  value === null ? "—" : value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });

/** O que a promoção dá: percentual, preço promocional, leve e pague ou a partir de quantas unidades. */
function promotionText(promotion: Promotion): string {
  if (promotion.kind === "buy_x_pay_y") return `leve ${promotion.buy_quantity}, pague ${promotion.pay_quantity}`;
  const value =
    promotion.promo_price !== null
      ? `por ${moneyText(promotion.promo_price)}`
      : `${(promotion.percent ?? 0).toLocaleString("pt-BR", { maximumFractionDigits: 2 })}% de desconto`;
  return promotion.kind === "quantity" ? `${value} a partir de ${promotion.min_quantity} un` : value;
}

// O fim pode ser 0h do dia seguinte (promoção em lote e importada) ou 23:59:59: o último dia é o do instante anterior.
const untilText = (value: string | null) =>
  value === null
    ? "sem data para acabar"
    : `até ${new Date(Date.parse(value) - 1).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" })}`;

/** Menor e média da concorrência numa célula: da cidade da filial, se houver; senão, de todas. */
function CompetitorCell({ result, productId }: { result: CompetitorResult; productId: string }) {
  const item = result.items.find((entry) => entry.product_id === productId);
  const summary = item?.city ?? item?.all;
  if (!item || !summary) return <small>Sem preços</small>;
  return (
    <>
      {moneyText(summary.min)} a {moneyText(summary.max)}
      <br />
      <small>
        média {moneyText(summary.average)} · {summary.count} {summary.count === 1 ? "venda" : "vendas"}
        {item.city ? ` em ${result.city ?? "sua cidade"}` : " (outras cidades)"}
      </small>
    </>
  );
}

/** Enter num campo não envia a tela: aplicar, agendar e descartar só pelos botões. */
function blockEnter(event: KeyboardEvent<HTMLFormElement>) {
  if (event.key === "Enter" && (event.target as HTMLElement).tagName === "INPUT") event.preventDefault();
}

/** Cancela o agendamento de um produto (formulário próprio, fora da tabela de escolhas). */
function CancelSchedule({ invoiceId, productId, back }: { invoiceId: string; productId: string; back: string }) {
  const [state, action, pending] = useActionState<PricesState, FormData>(cancelPriceSchedule, {});
  return (
    <form action={action}>
      <input type="hidden" name="invoiceId" value={invoiceId} />
      <input type="hidden" name="productId" value={productId} />
      <input type="hidden" name="back" value={back} />
      <button type="submit" disabled={pending}>
        {pending ? "Cancelando..." : "Cancelar agendamento"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

type DecisionProps = {
  /** Nota da aba; na tela de pendências cada item traz a sua. */
  invoiceId: string | null;
  items: PriceItem[];
  /** Todos os itens da tela: um produto pode passar de uma lista para a outra depois de gravar. */
  seed?: PriceItem[];
  canApply: boolean;
  today: string;
  back: string;
  /** As colunas escolhidas ficam guardadas no navegador por pessoa. */
  userId: string;
  competitors?: ApiResult<CompetitorResult> | null;
  showInvoice?: boolean;
};

/** A decisão de preços com os produtos sem mudança (dentro do intervalo ou sem diferença) separados, numa linha recolhida. */
export function PriceDecisions({
  items: data,
  families,
  ...props
}: Omit<DecisionProps, "seed" | "items"> & { items: PriceItemData[]; families?: PriceFamilies }) {
  const items = useMemo(() => withFamilies(data, families), [data, families]);
  const inside = items.filter((item) => item.in_range);
  const outside = items.filter((item) => !item.in_range);
  return (
    <div className={styles.stack}>
      {outside.length > 0 && <DecisionTable {...props} items={outside} seed={items} />}
      {inside.length > 0 && (
        <>
          {outside.length === 0 && <p className={styles.hint}>Nenhum produto com preço para decidir.</p>}
          <details>
            <summary>
              {inside.length} {inside.length === 1 ? "produto" : "produtos"} que {inside.length === 1 ? "fica" : "ficam"} com o preço de hoje
            </summary>
            <p className={styles.hint}>
              A diferença entre o preço sugerido e o da rede está no intervalo cadastrado em Estrutura de produtos, ou não há diferença (por
              exemplo, produto sem margem para sugerir preço). Para mudar algum mesmo assim, marque e aplique aqui.
            </p>
            <DecisionTable {...props} items={inside} seed={items} />
          </details>
        </>
      )}
    </div>
  );
}

/**
 * Tabela de decisão de preços (na aba da nota e na tela de pendências). Margem e preço se recalculam
 * como no cadastro do produto; editar marca a linha. Só as linhas marcadas são aplicadas, agendadas
 * ou descartadas; as outras continuam pendentes.
 */
function DecisionTable({
  invoiceId,
  items,
  seed = items,
  canApply,
  today,
  back,
  userId,
  competitors = null,
  showInvoice = false,
}: DecisionProps) {
  const [state, action, pending] = useActionState<PricesState, FormData>(decidePrices, {});
  const open = items.filter((item) => item.decision?.status !== "scheduled");
  const scheduled = items.filter((item) => item.decision?.status === "scheduled");
  const keyOf = (item: PriceItem) => `${item.invoice_id ?? invoiceId}:${item.product_id}`;
  const initial = seed.filter((item) => item.decision?.status !== "scheduled");
  const [prices, setPrices] = useState<Record<string, string>>(() =>
    Object.fromEntries(initial.map((item) => [keyOf(item), fieldText(item.suggested_price ?? item.network_price)])),
  );
  const [margins, setMargins] = useState<Record<string, string>>(() =>
    Object.fromEntries(
      initial.map((item) => {
        const price = item.suggested_price ?? item.network_price;
        const margin = item.margin_percent ?? (price !== null && price > 0 ? marginFor(item.entry_cost, price) : null);
        return [keyOf(item), fieldText(margin)];
      }),
    ),
  );
  const [chosen, setChosen] = useState<Record<string, boolean>>({});
  const [families, setFamilies] = useState<Record<string, boolean>>(() =>
    Object.fromEntries(initial.filter((item) => item.family).map((item) => [keyOf(item), true])),
  );
  // Markup (sobre o custo): a mesma conta da margem vista pelo custo; só a margem é gravada.
  const [markups, setMarkups] = useState<Record<string, string>>(() =>
    Object.fromEntries(
      Object.entries(margins).map(([key, text]) => {
        const margin = parseNumber(text);
        return [key, fieldText(margin === null ? null : markupFromMargin(margin))];
      }),
    ),
  );
  const [closing, setClosing] = useState<Record<string, boolean>>({});
  const [scheduleFor, setScheduleFor] = useState("");
  // Produto em foco (clicado ou com o cursor num campo dele): é o da tabela da concorrência.
  const [focused, setFocused] = useState<string | null>(null);

  const changePrice = (item: PriceItem, value: string) => {
    const key = keyOf(item);
    setPrices({ ...prices, [key]: value });
    const price = parseNumber(value);
    if (price !== null && price > 0 && item.entry_cost > 0) {
      setMargins({ ...margins, [key]: fieldText(marginFor(item.entry_cost, price)) });
      setMarkups({ ...markups, [key]: fieldText(markupFromPrice(item.entry_cost, price)) });
    }
    setChosen({ ...chosen, [key]: true });
  };
  const changeMargin = (item: PriceItem, value: string) => {
    const key = keyOf(item);
    setMargins({ ...margins, [key]: value });
    const margin = parseNumber(value);
    if (margin !== null) setMarkups({ ...markups, [key]: fieldText(markupFromMargin(margin)) });
    if (margin !== null && margin < 100 && item.entry_cost > 0) setPrices({ ...prices, [key]: fieldText(priceFor(item.entry_cost, margin)) });
    setChosen({ ...chosen, [key]: true });
  };
  const formatField = (
    setter: (next: Record<string, string>) => void,
    current: Record<string, string>,
    item: PriceItem,
    places: DecimalPlaces,
  ) => {
    const key = keyOf(item);
    const next = formatDecimalText(current[key] ?? "", places);
    if (next !== (current[key] ?? "")) setter({ ...current, [key]: next });
  };
  const changeMarkup = (item: PriceItem, value: string) => {
    const key = keyOf(item);
    setMarkups({ ...markups, [key]: value });
    const markup = parseNumber(value);
    if (markup !== null) {
      setMargins({ ...margins, [key]: fieldText(marginFromMarkup(markup)) });
      if (item.entry_cost > 0) setPrices({ ...prices, [key]: fieldText(priceFromMarkup(item.entry_cost, markup)) });
    }
    setChosen({ ...chosen, [key]: true });
  };

  const picked = open.filter((item) => chosen[keyOf(item)]);
  const choices = picked.map((item) => {
    const key = keyOf(item);
    const price = parseNumber(prices[key] ?? "");
    return {
      invoiceId: item.invoice_id ?? invoiceId,
      productId: item.product_id,
      price: price ?? prices[key] ?? "",
      margin: parseNumber(margins[key] ?? ""),
      family: families[key] ?? false,
      closeExceptions: closing[key] ?? false,
    };
  });
  const exceptionsOf = (item: PriceItem) => [
    ...item.exceptions.map((e) => ({ ...e, product: null as string | null })),
    ...(item.family?.products ?? []).flatMap((related) =>
      related.has_pmc ? [] : related.exceptions.map((e) => ({ ...e, product: related.product_name as string | null })),
    ),
  ];
  const withExceptions = open.filter((item) => exceptionsOf(item).length > 0);
  const withFamily = open.filter((item) => item.family);
  const minDate = (() => {
    const next = new Date(`${today}T12:00:00Z`);
    next.setUTCDate(next.getUTCDate() + 1);
    return next.toISOString().slice(0, 10);
  })();

  const nextOf = (item: PriceItem) => parseNumber(prices[keyOf(item)] ?? "");
  const current = open.find((item) => keyOf(item) === focused) ?? open[0];
  const summaryOf = (item: PriceItem) => {
    const entry = competitors?.ok ? competitors.data.items.find((found) => found.product_id === item.product_id) : undefined;
    return entry?.city ?? entry?.all ?? null;
  };
  const money = (value: number | null, empty = "—") => (value === null ? empty : moneyText(value));
  // A ordem pelo título usa o que veio da nota, não o que está sendo digitado: a linha não foge do cursor.
  const columns: DataTableColumn<PriceItem>[] = [
    {
      id: "product",
      label: "Produto",
      text: (item) => [item.product_code, item.product_name, item.xml_name, item.barcode, item.supplier_code].filter(Boolean).join(" "),
      sort: (item) => item.product_name,
      render: (item) => (
        <div style={{ minWidth: "18rem", maxWidth: "26rem", marginInline: "auto", whiteSpace: "normal" }}>
          {item.product_code} · {item.product_name}
          <small>No XML: {item.xml_name}</small>
          <small>
            Código de barras {item.barcode ?? "—"} · no fornecedor {item.supplier_code} · fracionamento {fractionText(item.fraction)}
          </small>
          {item.decision?.status === "failed" && (
            <small className={styles.warning}>O agendamento não foi aplicado: {item.decision.message}</small>
          )}
        </div>
      ),
    },
    ...(showInvoice
      ? [
          {
            id: "invoice",
            label: "Nota",
            text: (item: PriceItem) => `${item.invoice_number}/${item.invoice_series} ${item.supplier_name} ${item.branch_name}`,
            sort: (item: PriceItem) => item.invoice_number ?? 0,
            render: (item: PriceItem) => (
              <>
                <a href={`/notas/${item.invoice_id}?aba=precos`}>
                  {item.invoice_number}/{item.invoice_series}
                </a>
                <small>
                  {item.supplier_name} · {item.branch_name}
                </small>
              </>
            ),
          },
        ]
      : []),
    { id: "previous_cost", label: "Custo antes", numeric: true, text: (item) => costText(item.previous_cost), sort: (item) => item.previous_cost ?? 0 },
    { id: "entry_cost", label: "Custo da entrada", numeric: true, text: (item) => costText(item.entry_cost), sort: (item) => item.entry_cost },
    {
      id: "margin",
      label: "Margem (%)",
      numeric: true,
      text: (item) => margins[keyOf(item)] ?? "",
      sort: (item) => item.margin_percent ?? 0,
      render: (item) => (
        <>
          <input
            inputMode="decimal"
            size={6}
            style={{ width: "5rem" }}
            value={margins[keyOf(item)] ?? ""}
            disabled={!canApply}
            aria-label={`Margem de ${item.product_name}`}
            onChange={(e) => changeMargin(item, e.target.value)}
            onBlur={() => formatField(setMargins, margins, item, PERCENT)}
          />
          {item.margin_source && <small>{MARGIN_SOURCE[item.margin_source]}</small>}
        </>
      ),
    },
    {
      id: "markup",
      label: "Markup (%)",
      numeric: true,
      text: (item) => markups[keyOf(item)] ?? "",
      sort: (item) => item.margin_percent ?? 0,
      render: (item) => (
        <input
          inputMode="decimal"
          size={6}
          style={{ width: "5rem" }}
          value={markups[keyOf(item)] ?? ""}
          disabled={!canApply}
          aria-label={`Markup de ${item.product_name}`}
          onChange={(e) => changeMarkup(item, e.target.value)}
          onBlur={() => formatField(setMarkups, markups, item, PERCENT)}
        />
      ),
    },
    {
      id: "network_price",
      label: "Preço da rede hoje",
      numeric: true,
      text: (item) => money(item.network_price, "sem preço"),
      sort: (item) => item.network_price ?? 0,
    },
    {
      id: "new_price",
      label: "Preço novo da rede",
      numeric: true,
      text: (item) => prices[keyOf(item)] ?? "",
      sort: (item) => item.suggested_price ?? item.network_price ?? 0,
      render: (item) => {
        const next = nextOf(item);
        return (
          <>
            <input
              inputMode="decimal"
              size={9}
              style={{ width: "6.5rem" }}
              value={prices[keyOf(item)] ?? ""}
              disabled={!canApply}
              aria-label={`Preço novo de ${item.product_name}`}
              onChange={(e) => changePrice(item, e.target.value)}
              onBlur={() => formatField(setPrices, prices, item, MONEY)}
            />{" "}
            <button
              type="button"
              title="Manter o preço da rede de hoje"
              aria-label={`Manter o preço da rede de hoje de ${item.product_name}`}
              disabled={!canApply || item.network_price === null}
              onClick={() => item.network_price !== null && changePrice(item, fieldText(item.network_price))}
            >
              Manter
            </button>
            {item.suggested_price === null && <small>Sem margem para sugerir</small>}
            {item.pmc !== null && next !== null && next > item.pmc && (
              <small className={styles.warning}>{item.uses_pmc ? "Acima do PMC: com Respeita PMC, não vai gravar" : "Acima do PMC"}</small>
            )}
          </>
        );
      },
    },
    {
      id: "change_value",
      label: "Valor da alteração",
      numeric: true,
      text: (item) => {
        const change = changeValue(item.network_price, nextOf(item));
        return change === null ? "" : signedMoney(change);
      },
      sort: (item) => changeValue(item.network_price, item.suggested_price ?? item.network_price) ?? 0,
    },
    {
      id: "change",
      label: "Variação",
      numeric: true,
      text: (item) => {
        const change = variation(item.network_price, nextOf(item));
        return change === null ? "" : percentText(change);
      },
      sort: (item) => variation(item.network_price, item.suggested_price ?? item.network_price) ?? 0,
    },
    {
      id: "promotions",
      label: "Promoção na entrada",
      text: (item) => item.promotions.map((promotion) => `${promotion.name} ${promotionText(promotion)}`).join(" ") || "—",
      sort: (item) => item.promotions[0]?.name ?? "",
      render: (item) =>
        item.promotions.length === 0
          ? "—"
          : item.promotions.map((promotion) => (
              <div key={promotion.id}>
                {promotion.name}
                <small>
                  {promotionText(promotion)}, {untilText(promotion.valid_to)}
                  {promotion.branch_only ? " (só nesta filial)" : ""}
                </small>
              </div>
            )),
    },
    { id: "factory_price", label: "Preço fábrica", numeric: true, text: (item) => money(item.factory_price), sort: (item) => item.factory_price ?? 0 },
    { id: "pmc", label: "PMC", numeric: true, text: (item) => money(item.pmc), sort: (item) => item.pmc ?? 0 },
    {
      id: "uses_pmc",
      label: "Respeita PMC",
      text: () => "",
      sort: (item) => (item.uses_pmc ? 0 : 1),
      render: (item) => <UsesPmcToggle productId={item.product_id} initial={item.uses_pmc} disabled={!canApply} back={back} label="Respeita" compact />,
    },
    ...(competitors
      ? [
          {
            id: "competitors",
            label: "Concorrência",
            text: (item: PriceItem) => (summaryOf(item) ? "" : "Sem preços"),
            sort: (item: PriceItem) => summaryOf(item)?.min ?? 0,
            render: (item: PriceItem) => (competitors.ok ? <CompetitorCell result={competitors.data} productId={item.product_id} /> : "—"),
          },
        ]
      : []),
    {
      id: "family",
      label: "Família de preço",
      text: (item) => item.family?.name ?? "—",
      sort: (item) => item.family?.name ?? "",
      render: (item) =>
        item.family ? (
          <label className={styles.check}>
            <input
              type="checkbox"
              checked={families[keyOf(item)] ?? false}
              disabled={!canApply}
              onChange={(e) => setFamilies({ ...families, [keyOf(item)]: e.target.checked })}
            />
            {item.family.name} ({item.family.products.length})
          </label>
        ) : (
          "—"
        ),
    },
  ];

  return (
    <div className={styles.stack}>
      {open.length > 0 && (
        <form action={action} onKeyDown={blockEnter} className={styles.stack}>
          <input type="hidden" name="back" value={back} />
          <input type="hidden" name="choices" value={JSON.stringify(choices)} />
          <DataTable
            rows={open}
            columns={columns}
            storageKey={`suri.tabela.precos-da-entrada.${userId}`}
            rowKey={keyOf}
            defaultSort={{ id: "", desc: false }}
            itemLabel={["produto", "produtos"]}
            emptyText="Nenhum produto."
            selection={{
              selected: new Set(picked.map(keyOf)),
              onChange: (next) => setChosen(Object.fromEntries([...next].map((key) => [key, true]))),
              canSelect: () => canApply,
              label: (item) => item.product_name,
            }}
            rowTone={(item) => rowTone(item.network_price, nextOf(item))}
            activeRow={competitors && current ? keyOf(current) : undefined}
            onRowFocus={competitors ? (item) => setFocused(keyOf(item)) : undefined}
          />

          {competitors && (
            <>
              <h3>Preços da concorrência</h3>
              {competitors.ok ? (
                <>
                  <p className={styles.hint}>
                    Do produto em foco na tabela de cima: clique na linha ou num campo para trocar. Vendas guardadas no Catálogo, consultadas
                    agora; as da cidade da filial desta nota vêm primeiro.
                  </p>
                  {current && (
                    <>
                      <p aria-live="polite">
                        <strong>
                          {current.product_code} · {current.product_name}
                        </strong>
                      </p>
                      <CompetitorTable
                        item={competitors.data.items.find((entry) => entry.product_id === current.product_id)}
                        city={competitors.data.city}
                      />
                    </>
                  )}
                </>
              ) : (
                <ErrorNotice error={competitors.error} />
              )}
            </>
          )}

          {withExceptions.length > 0 && (
            <>
              <h3>Lojas com preço específico</h3>
              <p className={styles.hint}>
                Estes produtos têm preço próprio em alguma loja, cadastrado à mão. O preço novo é o da rede: decida, em cada produto, se a
                loja continua com o preço dela ou passa a seguir a rede.
              </p>
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Produto</th>
                      <th>Loja com preço específico</th>
                      <th>O que fazer</th>
                    </tr>
                  </thead>
                  <tbody>
                    {withExceptions.map((item) => (
                      <tr key={keyOf(item)}>
                        <td>
                          {item.product_code} · {item.product_name}
                        </td>
                        <td>
                          {exceptionsOf(item).map((e) => (
                            <div key={`${e.product ?? ""}-${e.branch_id}`}>
                              {e.branch_name}: {moneyText(e.price)}
                              {e.product ? ` (${e.product}, da família)` : ""}
                            </div>
                          ))}
                        </td>
                        <td>
                          <select
                            value={closing[keyOf(item)] ? "close" : "keep"}
                            disabled={!canApply}
                            aria-label={`Preço específico de ${item.product_name}`}
                            onChange={(e) => setClosing({ ...closing, [keyOf(item)]: e.target.value === "close" })}
                          >
                            <option value="keep">Manter o preço específico da loja</option>
                            <option value="close">Encerrar: a loja passa a seguir a rede</option>
                          </select>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </>
          )}

          {withFamily.length > 0 && (
            <>
              <h3>Produtos relacionados pela família de preço</h3>
              <p className={styles.hint}>
                Com a família marcada na tabela de cima, estes produtos ganham o mesmo preço novo (menos os que têm PMC). Cada produto
                aparece uma vez; os que já estão na tabela de cima não se repetem aqui.
              </p>
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Família</th>
                      <th>Relacionado</th>
                      <th>Preço da rede hoje</th>
                      <th>Fica com</th>
                    </tr>
                  </thead>
                  <tbody>
                    {relatedFamilies(withFamily).flatMap((group) => {
                      const next = [
                        ...new Set(
                          group.items
                            .filter((item) => families[keyOf(item)])
                            .map((item) => parseNumber(prices[keyOf(item)] ?? ""))
                            .filter((price): price is number => price !== null),
                        ),
                      ];
                      const result = next.length === 0 ? "—" : next.length === 1 ? moneyText(next[0]) : "preços diferentes nesta lista";
                      return group.products.map((related) => (
                        <tr key={`${group.key}-${related.product_id}`}>
                          <td>{group.name}</td>
                          <td>
                            {related.product_code} · {related.product_name}
                          </td>
                          <td>{related.network_price === null ? "sem preço" : moneyText(related.network_price)}</td>
                          <td>{related.has_pmc ? "Tem PMC: não muda" : result}</td>
                        </tr>
                      ));
                    })}
                  </tbody>
                </table>
              </div>
            </>
          )}

          {canApply && (
            <div className={styles.inline}>
              <button type="submit" name="intent" value="apply" disabled={pending || picked.length === 0}>
                {pending ? "Gravando..." : `Aplicar agora (${picked.length})`}
              </button>
              <label>
                Agendar para
                <input type="date" name="scheduleFor" min={minDate} value={scheduleFor} onChange={(e) => setScheduleFor(e.target.value)} />
              </label>
              <button type="submit" name="intent" value="schedule" disabled={pending || picked.length === 0 || scheduleFor === ""}>
                Agendar os marcados
              </button>
              <button
                type="submit"
                name="intent"
                value="discard"
                disabled={pending || picked.length === 0}
                onClick={(event) => {
                  const total = `${picked.length} ${picked.length === 1 ? "produto" : "produtos"}`;
                  if (!window.confirm(`Descartar ${total}? O preço não muda e eles saem das pendências.`)) event.preventDefault();
                }}
              >
                Descartar os marcados
              </button>
            </div>
          )}
          <p className={styles.hint}>
            Só os produtos marcados são gravados (editar a margem ou o preço marca a linha). Os outros ficam pendentes, aqui e em Compras ›
            Preços pendentes. O agendamento aplica às 0h do dia escolhido, em nome de quem agendou.
          </p>
        </form>
      )}

      {(state.applied ?? 0) + (state.scheduled ?? 0) + (state.discarded ?? 0) > 0 && (
        <p className={styles.success} role="status">
          {[
            state.applied ? `${state.applied} ${state.applied === 1 ? "preço aplicado" : "preços aplicados"}` : null,
            state.scheduled ? `${state.scheduled} ${state.scheduled === 1 ? "produto agendado" : "produtos agendados"}` : null,
            state.discarded ? `${state.discarded} ${state.discarded === 1 ? "produto descartado" : "produtos descartados"}` : null,
          ]
            .filter(Boolean)
            .join("; ")}
          .
        </p>
      )}
      <ErrorNotice error={state.error} />

      {scheduled.length > 0 && (
        <>
          <h3>Agendados</h3>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Produto</th>
                  {showInvoice && <th>Nota</th>}
                  <th>Preço novo da rede</th>
                  <th>Margem</th>
                  <th>Aplica em</th>
                  <th>Agendado por</th>
                  {canApply && <th>Ações</th>}
                </tr>
              </thead>
              <tbody>
                {scheduled.map((item) => (
                  <tr key={keyOf(item)}>
                    <td>
                      {item.product_code} · {item.product_name}
                    </td>
                    {showInvoice && (
                      <td>
                        {item.invoice_number}/{item.invoice_series}
                      </td>
                    )}
                    <td>{moneyText(item.decision?.price ?? null)}</td>
                    <td>{item.decision?.margin_percent == null ? "—" : `${fieldText(item.decision.margin_percent)}%`}</td>
                    <td>{dayText(item.decision?.scheduled_for ?? null)}, às 0h</td>
                    <td>
                      {item.decision?.by ?? "—"}
                      <small>{item.decision ? dateTimeText(item.decision.at) : ""}</small>
                    </td>
                    {canApply && (
                      <td>
                        <CancelSchedule invoiceId={item.invoice_id ?? invoiceId ?? ""} productId={item.product_id} back={back} />
                      </td>
                    )}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </>
      )}
    </div>
  );
}

export function PricesSection({
  invoiceId,
  update,
  userId,
  competitors = null,
}: {
  invoiceId: string;
  update: PriceUpdate;
  userId: string;
  /** Preços da concorrência (do Catálogo, na hora); null quando o usuário não vê. */
  competitors?: ApiResult<CompetitorResult> | null;
}) {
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
      {(update.applied > 0 || update.discarded > 0) && (
        <p className={styles.hint}>
          Já decididos nesta nota: {update.applied} {update.applied === 1 ? "aplicado" : "aplicados"} e {update.discarded}{" "}
          {update.discarded === 1 ? "descartado" : "descartados"}.
        </p>
      )}
      {update.items.length === 0 && !update.done && (
        <p className={styles.hint}>Nenhum produto desta nota está pendente de atualização de preço.</p>
      )}
      {update.items.length > 0 && (
        <>
          <p className={styles.hint}>
            Aparecem os produtos cujo custo da entrada ficou diferente do custo da filial. A sugestão é o custo da entrada com a margem
            (preço = custo ÷ (1 − margem), ou custo × (1 + markup)): mudar a margem ou o markup recalcula o preço, e
            mudar o preço recalcula a margem e o markup; o botão &quot;Manter&quot; deixa no preço novo o preço
            da rede de hoje. A linha fica vermelha quando o preço novo sobe sobre o de hoje e azul quando baixa; o Valor da
            alteração (R$) e a Variação (%) mostram quanto. A Promoção na entrada lista os descontos da tela Descontos que valiam para o produto na filial no dia
            do lançamento da nota. &quot;Respeita PMC&quot; ligado faz o preço acima do PMC ser recusado ao gravar. Preço fábrica e PMC vêm do Catálogo, pela UF da filial da nota.
          </p>
          <p className={styles.hint}>
            O preço novo vale para a <strong>rede</strong> (todas as lojas); o custo e a margem ficam na filial desta nota.
            {!update.can_apply && " Para aplicar é preciso a permissão de preço em todas as filiais."}
          </p>
          <PriceDecisions
            invoiceId={invoiceId}
            items={update.items}
            families={update.families}
            canApply={update.can_apply}
            today={update.today}
            back={`/notas/${invoiceId}?aba=precos`}
            userId={userId}
            competitors={competitors}
          />
        </>
      )}
    </section>
  );
}
