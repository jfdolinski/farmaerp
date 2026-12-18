"use client";

import { type FormEvent, type ReactNode, useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { COST, formatDecimalOnBlur, MONEY, PERCENT } from "../shell/decimal-field";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { ProductFormState, savePriceRow, setStatus } from "./actions";
import { moneyText, noticeText, STATUS_LABELS, statusLabel } from "./commercial-format";
import type { BranchRow } from "./commercial-ui";
import type { Pricing } from "./pricing-ui";
import { marginFromMarkup, markupFromMargin, markupFromPrice, priceFromMarkup } from "./markup";
import { UsesPmcToggle } from "./uses-pmc";

const STATUS_STYLES: Record<string, string> = {
  active: styles.active,
  on_order: styles.pending,
  blocked: styles.blocked,
  inactive: styles.offline,
};

// Larguras fixas: a planilha cabe na tela sem rolagem lateral.
const NUMBER_FIELD = { width: "6.5rem" };
const PERCENT_FIELD = { width: "5rem" };
const REASON_FIELD = { width: "10rem" };
// Ao sair do campo: vírgula e casas fixas (custo de 2 a 6, como o campo mostra).
const costBlur = formatDecimalOnBlur(COST);
const percentBlur = formatDecimalOnBlur(PERCENT);
const moneyBlur = formatDecimalOnBlur(MONEY);

/** Valor para o campo de digitação: vírgula decimal, sem separador de milhar. */
const fieldText = (value: string | number | null | undefined, maxDigits = 2) =>
  value === null || value === undefined || value === ""
    ? ""
    : Number(value).toLocaleString("pt-BR", {
        minimumFractionDigits: 2,
        maximumFractionDigits: Math.max(2, maxDigits),
        useGrouping: false,
      });
const percentText = (value: number | null | undefined) =>
  value === null || value === undefined ? "—" : `${value.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`;
const costText = (value: number | null | undefined) =>
  value === null || value === undefined
    ? "—"
    : value.toLocaleString("pt-BR", { style: "currency", currency: "BRL", maximumFractionDigits: 4 });

/** Lê o campo como número; vazio usa o valor herdado (data-inherited), quando há. */
function fieldNumber(input: HTMLInputElement | null): number | null {
  if (!input) return null;
  const raw = (input.value.trim() || input.dataset.inherited || "").trim();
  const value = raw.includes(",") ? raw.replaceAll(".", "").replace(",", ".") : raw;
  const parsed = Number(value);
  return value === "" || !Number.isFinite(parsed) ? null : parsed;
}

/**
 * Recalcula a linha enquanto a pessoa digita (preço = custo ÷ (1 − margem) = custo × (1 + markup)):
 * margem, markup ou custo mudam o preço de venda; o preço de venda muda a margem e o markup; margem e
 * markup mudam um ao outro. Só a margem é gravada.
 */
function recalculate(form: string, changed: "cost" | "margin" | "markup" | "price") {
  const field = (name: string) =>
    document.querySelector<HTMLInputElement>(`input[form="${form}"][name="${name}"]:not([type="hidden"])`);
  const set = (name: string, value: number | null) => {
    const target = field(name);
    if (target && value !== null) target.value = fieldText(value);
  };
  if (changed === "margin") {
    const margin = fieldNumber(field("margin"));
    set("markup", margin === null ? null : markupFromMargin(margin));
  } else if (changed === "markup") {
    const markup = fieldNumber(field("markup"));
    set("margin", markup === null ? null : marginFromMarkup(markup));
  }
  const cost = fieldNumber(field("cost"));
  if (cost === null || cost <= 0) return;
  if (changed === "price") {
    const price = fieldNumber(field("price"));
    if (price === null || price <= 0) return;
    set("margin", Math.round((1 - cost / price) * 10000) / 100);
    set("markup", markupFromPrice(cost, price));
  } else if (changed === "markup") {
    const markup = fieldNumber(field("markup"));
    if (markup === null || markup < 0) return;
    set("price", priceFromMarkup(cost, markup));
  } else {
    const margin = fieldNumber(field("margin"));
    if (margin === null || margin >= 100) return;
    set("price", Math.round((cost / (1 - margin / 100)) * 100) / 100);
  }
}

/** Markup da margem gravada (ou herdada), para mostrar e para o campo. */
const markupOf = (margin: string | number | null | undefined) =>
  margin === null || margin === undefined || margin === "" ? null : markupFromMargin(Number(margin));

/** PMC que vale na rede: um por estado (e região) onde a rede tem loja. */
interface NetworkPmc {
  key: string;
  state: string;
  region: string | null;
  value: string | null;
  /** Preço fábrica do Catálogo no estado. */
  factory: string | null;
}

function networkPmc(grid: BranchRow[]): NetworkPmc[] {
  const found = new Map<string, NetworkPmc>();
  for (const row of grid) {
    if (!row.state) continue;
    const key = `${row.state}|${row.pmc_region ?? ""}`;
    if (!found.has(key)) found.set(key, { key, state: row.state, region: row.pmc_region, value: row.pmc, factory: row.factory_price });
  }
  return [...found.values()].sort((a, b) => a.key.localeCompare(b.key));
}

/** Custo médio da rede: a média simples do custo médio das filiais que têm custo. */
function networkAverage(averageCosts: Record<string, string | null> | null): number | null {
  const values = Object.values(averageCosts ?? {})
    .filter((value): value is string => value !== null && value !== "")
    .map(Number)
    .filter((value) => Number.isFinite(value));
  return values.length === 0 ? null : values.reduce((sum, value) => sum + value, 0) / values.length;
}

/**
 * Preços do produto em planilha, no modelo dos códigos de barras: a rede na primeira linha, com
 * custo, margem, preço, PMC e status padrão; embaixo só as lojas com preço, margem, custo ou status
 * próprios (as outras entram pelo "Adicionar filial"). A coluna Status mostra o status de cada linha;
 * a filial sem status próprio segue o da rede. A ação de status vale para as linhas marcadas.
 * Cada linha é um formulário próprio (os campos apontam para ele pelo atributo form). Os campos
 * levam como key o valor gravado: quando ele muda no servidor, o campo é refeito com o valor novo.
 */
export function PriceSheet({
  productId,
  grid,
  networkPrice,
  pricing,
  canPrice,
  canStatus,
  networkStatus,
  averageCosts,
  usesPmc,
}: {
  productId: string;
  grid: BranchRow[];
  networkPrice: string | null;
  pricing: Pricing | null;
  canPrice: boolean;
  canStatus: boolean;
  /** Status padrão da rede: a filial sem status próprio segue este. */
  networkStatus: string | null;
  /** Custo médio atual de cada filial (pelo id); vazio esconde a coluna (quem não vê compras). */
  averageCosts: Record<string, string | null> | null;
  /** "Respeita PMC" do produto: ligado, o preço acima do PMC é recusado ao salvar. */
  usesPmc: boolean;
}) {
  const [status, statusAction, statusPending] = useActionState<ProductFormState, FormData>(setStatus, {});
  const statusForm = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (status.done) statusForm.current?.reset();
  }, [status]);
  const statusFormId = `status-${productId}`;
  const showAverageCost = averageCosts !== null;
  const columns = 8 + (showAverageCost ? 1 : 0) + (canPrice ? 2 : 0);
  const branchPricing = (branchId: string) => pricing?.branches.find((item) => item.branch_id === branchId) ?? null;
  // Filial que segue a rede (sem preço, margem, custo nem status próprios) não aparece na planilha:
  // entra pelo "Adicionar filial" e sai de novo se a pessoa cancelar ou voltar a seguir a rede.
  const [added, setAdded] = useState<string[]>([]);
  const [picked, setPicked] = useState("");
  const filled = (row: BranchRow) => row.exception_price !== null || (branchPricing(row.branch_id)?.own ?? false);
  // Status próprio, ou (por segurança) diferente do da rede, também deixa a filial na planilha.
  const ownStatus = (row: BranchRow) => !row.follows_network || (networkStatus !== null && row.status !== networkStatus);
  const shown = grid.filter((row) => filled(row) || ownStatus(row) || added.includes(row.branch_id));
  // Quem só muda status também adiciona a filial, para marcá-la; quem muda preço, só onde pode editar.
  const addable =
    canPrice || canStatus
      ? grid.filter(
          (row) => !shown.includes(row) && (canStatus || (branchPricing(row.branch_id)?.can_edit ?? true)),
        )
      : [];
  const drop = (branchId: string) => setAdded((list) => list.filter((id) => id !== branchId));

  return (
    <div className={styles.stack}>
      {canPrice ? (
        <div>
          <UsesPmcToggle productId={productId} initial={usesPmc} back={`/produtos/${productId}?aba=precos`} />
        </div>
      ) : (
        <p className={styles.hint}>Respeita PMC: {usesPmc ? "sim (o preço acima do PMC é recusado)" : "não (o preço acima do PMC só é avisado)"}.</p>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Onde</th>
              <th>Status</th>
              {showAverageCost && <th>Custo médio atual</th>}
              <th>Custo de referência</th>
              <th>Margem (%)</th>
              <th>Markup (%)</th>
              <th>Preço de venda</th>
              <th>Preço fábrica</th>
              <th>PMC</th>
              {canPrice && <th>Motivo (opcional)</th>}
              {canPrice && <th>Ações</th>}
            </tr>
          </thead>
          <tbody>
            <NetworkRow
              productId={productId}
              price={networkPrice}
              pmc={networkPmc(grid)}
              pricing={pricing}
              canPrice={canPrice}
              showAverageCost={showAverageCost}
              averageCost={networkAverage(averageCosts)}
              status={
                <StatusCell
                  status={networkStatus}
                  label="Rede"
                  canStatus={canStatus}
                  formId={statusFormId}
                  name="network"
                  value="true"
                  origin="Padrão da rede"
                />
              }
            />
            {shown.map((row) => (
              <BranchPriceRow
                key={row.branch_id}
                productId={productId}
                row={row}
                networkPrice={networkPrice}
                pricing={branchPricing(row.branch_id)}
                averageCost={averageCosts?.[row.branch_id] ?? null}
                showAverageCost={showAverageCost}
                canPrice={canPrice}
                filled={filled(row) || ownStatus(row)}
                onLeave={() => drop(row.branch_id)}
                status={
                  <StatusCell
                    status={row.status}
                    label={row.branch_name}
                    canStatus={canStatus}
                    formId={statusFormId}
                    name="branchIds"
                    value={row.branch_id}
                    origin={row.follows_network ? "Segue a rede" : "Status próprio da loja"}
                    sellable={row.sellable}
                    notice={row.notice}
                  />
                }
              />
            ))}
            {grid.length === 0 && (
              <tr>
                <td colSpan={columns}>Nenhuma filial que você vê.</td>
              </tr>
            )}
          </tbody>
        </table>
      </div>
      {addable.length > 0 && (
        <div className={styles.inline}>
          <label>
            Filial
            <select value={picked} onChange={(event) => setPicked(event.target.value)}>
              <option value="">Escolha a filial</option>
              {addable.map((row) => (
                <option key={row.branch_id} value={row.branch_id}>
                  {row.branch_name}
                </option>
              ))}
            </select>
          </label>
          <button
            type="button"
            disabled={picked === ""}
            onClick={() => {
              setAdded((list) => [...list, picked]);
              setPicked("");
            }}
          >
            Adicionar filial
          </button>
        </div>
      )}
      {canStatus && (
        <form
          id={statusFormId}
          ref={statusForm}
          action={statusAction}
          onSubmit={keepValues(statusAction)}
          className={styles.stack}
        >
          <input type="hidden" name="productId" value={productId} />
          <div className={styles.inline}>
            <label>
              Novo status
              <select name="status" defaultValue="blocked">
                {Object.entries(STATUS_LABELS).map(([key, label]) => (
                  <option key={key} value={key}>
                    {label}
                  </option>
                ))}
                <option value="network">Seguir a rede (só filiais)</option>
              </select>
            </label>
            <label>
              Motivo
              <input name="reason" required maxLength={500} size={40} />
            </label>
            <button type="submit" disabled={statusPending}>
              Aplicar às linhas marcadas
            </button>
          </div>
          <ErrorNotice error={status.error} />
          {status.done && (
            <p className={styles.success} role="status">
              Status atualizado.
            </p>
          )}
        </form>
      )}
      <p className={styles.hint}>
        O preço da rede vale para todas as lojas. Importações e entradas de nota atualizam só o preço da rede. A
        margem é sobre o preço (preço = custo ÷ (1 − margem)) e o markup é sobre o custo (preço = custo × (1 +
        markup)): mudar a margem, o markup ou o custo recalcula o preço de venda, e mudar o preço de venda
        recalcula a margem e o markup. Só a margem é gravada; o markup é a mesma conta vista pelo custo. O preço
        fábrica e o PMC vêm do Catálogo, pelo estado de cada filial. O status da rede vale para as lojas que
        seguem a rede; a loja com status próprio não muda com ele (“Seguir a rede” desfaz o status próprio).
      </p>
    </div>
  );
}

/**
 * Coluna Status da planilha: a marcação para a ação de status, o status em vigor, de onde ele vem e,
 * nas filiais, se o produto vende ali (com o aviso, quando há).
 */
function StatusCell({
  status,
  label,
  canStatus,
  formId,
  name,
  value,
  origin,
  sellable,
  notice,
}: {
  status: string | null;
  label: string;
  canStatus: boolean;
  formId: string;
  name: "network" | "branchIds";
  value: string;
  origin: string;
  sellable?: boolean | null;
  notice?: string | null;
}) {
  return (
    <td style={{ whiteSpace: "nowrap" }}>
      {canStatus && (
        <input
          type="checkbox"
          form={formId}
          name={name}
          value={value}
          aria-label={`Marcar ${label}`}
          // Inativo só sai pela reativação, que pede a senha.
          disabled={status === "inactive"}
        />
      )}{" "}
      {status === null ? (
        "—"
      ) : (
        <span className={`${styles.badge} ${STATUS_STYLES[status] ?? ""}`}>{statusLabel(status)}</span>
      )}
      <small>{origin}</small>
      {sellable !== undefined && <small>{sellable ? "Vende" : "Não vende"}</small>}
      {notice && <small className={styles.warning}>{noticeText(notice)}</small>}
    </td>
  );
}

/** Motivo da mudança, que vai para o histórico. Fica vazio de novo depois de salvar. */
function ReasonField({ form, label, done }: { form: string; label: string; done: ProductFormState }) {
  const input = useRef<HTMLInputElement>(null);
  useEffect(() => {
    if (done.done && !done.error && input.current) input.current.value = "";
  }, [done]);
  return <input ref={input} form={form} name="reason" maxLength={200} size={18} style={REASON_FIELD} aria-label={label} />;
}

function NetworkRow({
  productId,
  price,
  pmc,
  pricing,
  canPrice,
  showAverageCost,
  averageCost,
  status,
}: {
  productId: string;
  price: string | null;
  pmc: NetworkPmc[];
  pricing: Pricing | null;
  canPrice: boolean;
  showAverageCost: boolean;
  averageCost: number | null;
  /** Célula da coluna Status (a marcação aponta para o formulário de status). */
  status: ReactNode;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(savePriceRow, {});
  const form = `price-network-${productId}`;
  const margin = pricing?.network?.margin_percent ?? null;
  const cost = pricing?.network?.reference_cost ?? null;

  return (
    <tr>
      <td style={{ whiteSpace: "nowrap" }}>
        <strong>Rede</strong>
        <small>Todas as lojas</small>
      </td>
      {status}
      {/* Custo médio da rede: média das filiais. */}
      {showAverageCost && <td>{costText(averageCost)}</td>}
      <td>
        {canPrice ? (
          <>
            <input
              key={fieldText(cost, 6)}
              form={form}
              name="cost"
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder="0,00"
              aria-label="Custo de referência da rede"
              onInput={() => recalculate(form, "cost")}
              onBlur={costBlur}
              defaultValue={fieldText(cost, 6)}
            />
            <input form={form} type="hidden" name="was-cost" value={fieldText(cost, 6)} />
          </>
        ) : (
          costText(cost)
        )}
      </td>
      <td>
        {canPrice ? (
          <>
            <input
              key={fieldText(margin)}
              form={form}
              name="margin"
              inputMode="decimal"
              size={6}
              style={PERCENT_FIELD}
              placeholder="35,00"
              aria-label="Margem da rede"
              onInput={() => recalculate(form, "margin")}
              onBlur={percentBlur}
              defaultValue={fieldText(margin)}
            />
            <input form={form} type="hidden" name="was-margin" value={fieldText(margin)} />
          </>
        ) : (
          percentText(margin)
        )}
      </td>
      <td>
        {canPrice ? (
          <input
            key={fieldText(markupOf(margin))}
            form={form}
            name="markup"
            inputMode="decimal"
            size={6}
            style={PERCENT_FIELD}
            placeholder="53,85"
            aria-label="Markup da rede"
            onInput={() => recalculate(form, "markup")}
            onBlur={percentBlur}
            defaultValue={fieldText(markupOf(margin))}
          />
        ) : (
          percentText(markupOf(margin))
        )}
      </td>
      <td>
        {canPrice ? (
          <>
            <input
              key={fieldText(price)}
              form={form}
              name="price"
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder="0,00"
              aria-label="Preço de venda da rede"
              onInput={() => recalculate(form, "price")}
              onBlur={moneyBlur}
              defaultValue={fieldText(price)}
            />
            <input form={form} type="hidden" name="was-price" value={fieldText(price)} />
          </>
        ) : (
          moneyText(price)
        )}
      </td>
      {/* Preço fábrica vem do Catálogo, por estado: só leitura. */}
      <td>
        {pmc.length === 0 && "—"}
        {pmc.map((item) => (
          <span key={item.key}>
            {pmc.length > 1 && <small>{item.state}</small>}
            {moneyText(item.factory)}
          </span>
        ))}
      </td>
      <td>
        {pmc.length === 0 && "—"}
        {pmc.map((item) =>
          canPrice ? (
            <span key={item.key}>
              {pmc.length > 1 && <small>{item.state}</small>}
              <input
                key={fieldText(item.value)}
                form={form}
                name={`pmc-${item.key}`}
                inputMode="decimal"
                size={9}
                style={NUMBER_FIELD}
                placeholder="0,00"
                aria-label={`PMC da rede em ${item.state}`}
                onBlur={moneyBlur}
                defaultValue={fieldText(item.value)}
              />
              <input form={form} type="hidden" name={`was-pmc-${item.key}`} value={fieldText(item.value)} />
            </span>
          ) : (
            <span key={item.key}>
              {pmc.length > 1 && <small>{item.state}</small>}
              {moneyText(item.value)}
            </span>
          ),
        )}
      </td>
      {canPrice && (
        <td>
          <ReasonField form={form} label="Motivo da mudança na rede" done={state} />
        </td>
      )}
      {canPrice && (
        <td style={{ whiteSpace: "nowrap" }}>
          <form id={form} action={action} onSubmit={keepValues(action)} className={styles.inline}>
            <input type="hidden" name="productId" value={productId} />
            <button type="submit" name="intent" value="save" disabled={pending}>
              {pending ? "Salvando..." : "Salvar"}
            </button>
          </form>
          {state.done && !state.error && (
            <small className={styles.success} role="status">
              Salvo.
            </small>
          )}
          <ErrorNotice error={state.error} />
        </td>
      )}
    </tr>
  );
}

function BranchPriceRow({
  productId,
  row,
  networkPrice,
  pricing,
  averageCost,
  showAverageCost,
  canPrice,
  filled,
  onLeave,
  status,
}: {
  productId: string;
  row: BranchRow;
  networkPrice: string | null;
  pricing: Pricing["branches"][number] | null;
  averageCost: string | null;
  showAverageCost: boolean;
  canPrice: boolean;
  /** A filial tem preço, margem ou custo próprios (senão veio pelo "Adicionar preço filial"). */
  filled: boolean;
  /** Sai da planilha: cancelou o acréscimo ou voltou a seguir a rede. */
  onLeave: () => void;
  status: ReactNode;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(savePriceRow, {});
  const form = `price-${row.branch_id}`;
  const specific = row.exception_price !== null;
  const editable = canPrice && (pricing?.can_edit ?? true);
  const ownPricing = pricing?.own ?? false;
  const margin = ownPricing ? (pricing?.margin_percent ?? null) : null;
  const cost = ownPricing ? (pricing?.reference_cost ?? null) : null;

  // Preço específico é exceção: a pessoa decide sabendo que a loja deixa de acompanhar a rede.
  const submit = (event: FormEvent<HTMLFormElement>) => {
    const submitter = (event.nativeEvent as SubmitEvent).submitter as HTMLButtonElement | null;
    const typed = String(new FormData(event.currentTarget, submitter).get("price") ?? "").trim();
    if (submitter?.value === "save" && !specific && typed !== "") {
      const message =
        `${row.branch_name} vai ter preço específico e deixa de seguir o preço da rede` +
        `${networkPrice === null ? "" : ` (${moneyText(networkPrice)})`}.\n\n` +
        "Importações e entradas de nota não alteram o preço específico: ele só muda aqui, nesta tela.\n\n" +
        "Salvar o preço específico desta loja?";
      if (!window.confirm(message)) {
        event.preventDefault();
        return;
      }
    }
    // Voltar a seguir a rede tira a filial da planilha.
    if (submitter?.value === "follow") onLeave();
    keepValues(action)(event);
  };

  return (
    <tr>
      <td style={{ whiteSpace: "nowrap" }}>
        {row.branch_name}
        <small>{row.state ?? "Estado não informado"}</small>
      </td>
      {status}
      {showAverageCost && <td>{averageCost === null ? "—" : costText(Number(averageCost))}</td>}
      <td>
        {editable ? (
          <>
            <input
              key={fieldText(cost, 6)}
              form={form}
              name="cost"
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder={fieldText(pricing?.reference_cost, 6) || "0,00"}
              aria-label={`Custo de referência de ${row.branch_name}`}
              data-inherited={fieldText(pricing?.reference_cost, 6)}
              onInput={() => recalculate(form, "cost")}
              onBlur={costBlur}
              defaultValue={fieldText(cost, 6)}
            />
            <input form={form} type="hidden" name="was-cost" value={fieldText(cost, 6)} />
          </>
        ) : (
          costText(pricing?.reference_cost)
        )}
      </td>
      <td>
        {editable ? (
          <>
            <input
              key={fieldText(margin)}
              form={form}
              name="margin"
              inputMode="decimal"
              size={6}
              style={PERCENT_FIELD}
              placeholder={fieldText(pricing?.margin_percent) || "35,00"}
              aria-label={`Margem de ${row.branch_name}`}
              data-inherited={fieldText(pricing?.margin_percent)}
              onInput={() => recalculate(form, "margin")}
              onBlur={percentBlur}
              defaultValue={fieldText(margin)}
            />
            <input form={form} type="hidden" name="was-margin" value={fieldText(margin)} />
          </>
        ) : (
          percentText(pricing?.margin_percent)
        )}
        {pricing && <small>{ownPricing ? "Da loja" : "Segue a rede"}</small>}
      </td>
      <td>
        {editable ? (
          <input
            key={fieldText(markupOf(margin))}
            form={form}
            name="markup"
            inputMode="decimal"
            size={6}
            style={PERCENT_FIELD}
            placeholder={fieldText(markupOf(pricing?.margin_percent)) || "53,85"}
            aria-label={`Markup de ${row.branch_name}`}
            data-inherited={fieldText(markupOf(pricing?.margin_percent))}
            onInput={() => recalculate(form, "markup")}
            onBlur={percentBlur}
            defaultValue={fieldText(markupOf(margin))}
          />
        ) : (
          percentText(markupOf(pricing?.margin_percent))
        )}
      </td>
      <td>
        {editable ? (
          <>
            <input
              key={fieldText(row.exception_price)}
              form={form}
              name="price"
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder={networkPrice === null ? "0,00" : fieldText(networkPrice)}
              aria-label={`Preço específico de ${row.branch_name}`}
              data-inherited={fieldText(networkPrice)}
              onInput={() => recalculate(form, "price")}
              onBlur={moneyBlur}
              defaultValue={fieldText(row.exception_price)}
            />
            <input form={form} type="hidden" name="was-price" value={fieldText(row.exception_price)} />
          </>
        ) : (
          moneyText(row.effective_price)
        )}
        <small>{specific ? "Preço específico da loja" : "Segue a rede"}</small>
        {row.above_pmc && <small className={styles.warning}>Acima do PMC</small>}
      </td>
      <td>{moneyText(row.factory_price)}</td>
      <td>{moneyText(row.pmc)}</td>
      {canPrice && (
        <td>{editable && <ReasonField form={form} label={`Motivo da mudança em ${row.branch_name}`} done={state} />}</td>
      )}
      {canPrice && (
        <td style={{ whiteSpace: "nowrap" }}>
          {editable && (
            <form id={form} action={action} onSubmit={submit} className={styles.inline}>
              <input type="hidden" name="productId" value={productId} />
              <input type="hidden" name="branchId" value={row.branch_id} />
              <button type="submit" name="intent" value="save" disabled={pending}>
                {pending ? "Salvando..." : "Salvar"}
              </button>
              {specific && (
                <button type="submit" name="intent" value="follow" disabled={pending}>
                  Seguir a rede
                </button>
              )}
              {!filled && (
                <button type="button" onClick={onLeave} disabled={pending}>
                  Cancelar
                </button>
              )}
            </form>
          )}
          {state.done && !state.error && (
            <small className={styles.success} role="status">
              Salvo.
            </small>
          )}
          <ErrorNotice error={state.error} />
        </td>
      )}
    </tr>
  );
}
