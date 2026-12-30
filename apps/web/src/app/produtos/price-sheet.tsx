"use client";

import { type FormEvent, type ReactNode, useActionState, useEffect, useRef } from "react";
import { ErrorNotice } from "../error-notice";
import { COST, formatDecimalOnBlur, MONEY, PERCENT } from "../shell/decimal-field";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { ProductFormState, savePriceRow, setStatus } from "./actions";
import { moneyText, noticeText, STATUS_LABELS, statusLabel } from "./commercial-format";
import type { BranchRow } from "./commercial-ui";
import type { Pricing } from "./pricing-ui";
import { marginFromMarkup, markupFromMargin, markupFromPrice, priceFromMarkup, shownMargin } from "./markup";
import { UsesPmcToggle } from "./uses-pmc";
import { ReasonInput } from "../shell/reason-input";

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

/** Lê o campo como número; vazio não tem valor. */
function fieldNumber(input: HTMLInputElement | null): number | null {
  if (!input) return null;
  const raw = input.value.trim();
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

/** Markup da margem mostrada, para a coluna e para o campo. */
const markupOf = (margin: string | number | null | undefined) =>
  margin === null || margin === undefined || margin === "" ? null : markupFromMargin(Number(margin));

/**
 * Preços do produto em planilha, uma linha por filial, com a loja referência primeiro. Mudar custo,
 * margem, markup ou preço na loja referência muda em todas as filiais; em outra, só nela (a regra
 * fica no banco). O PMC é do estado: digitado numa linha, vale para as filiais do mesmo estado. A
 * ação de status vale para as linhas marcadas.
 * Cada linha é um formulário próprio (os campos apontam para ele pelo atributo form). Os campos
 * levam como key o valor gravado: quando ele muda no servidor, o campo é refeito com o valor novo.
 */
export function PriceSheet({
  productId,
  grid,
  pricing,
  canPrice,
  canStatus,
  networkStatus,
  averageCosts,
  usesPmc,
}: {
  productId: string;
  grid: BranchRow[];
  pricing: Pricing | null;
  canPrice: boolean;
  canStatus: boolean;
  /** Status padrão: vale para a filial sem status próprio. */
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
  const reference = pricing?.reference_branch_id ?? null;
  const rows = [...grid].sort((a, b) => Number(b.branch_id === reference) - Number(a.branch_id === reference));
  const referencePrice = grid.find((row) => row.branch_id === reference)?.effective_price ?? null;
  const differs = (row: BranchRow) =>
    reference !== null && row.branch_id !== reference && Number(row.effective_price ?? 0) !== Number(referencePrice ?? 0);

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
            {rows.map((row) => (
              <BranchPriceRow
                key={row.branch_id}
                productId={productId}
                row={row}
                isReference={row.branch_id === reference}
                different={differs(row)}
                // Só interessa à loja referência: quem perde o preço próprio quando o dela muda.
                others={row.branch_id === reference ? grid.filter(differs) : []}
                pricing={branchPricing(row.branch_id)}
                averageCost={averageCosts?.[row.branch_id] ?? null}
                showAverageCost={showAverageCost}
                canPrice={canPrice}
                status={
                  <StatusCell
                    status={row.status}
                    label={row.branch_name}
                    canStatus={canStatus}
                    formId={statusFormId}
                    value={row.branch_id}
                    origin={row.follows_network ? "Status padrão" : "Status próprio da loja"}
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
      {canStatus && (
        <form
          id={statusFormId}
          ref={statusForm}
          action={statusAction}
          onSubmit={keepValues(statusAction)}
          className={styles.stack}
        >
          <input type="hidden" name="productId" value={productId} />
          <label className={styles.check}>
            <input
              type="checkbox"
              name="network"
              value="true"
              // Inativo só sai pela reativação, que pede a senha.
              disabled={networkStatus === "inactive"}
            />{" "}
            Todas as filiais (muda o status padrão{networkStatus ? `, hoje ${statusLabel(networkStatus)}` : ""}; a loja com
            status próprio só muda se for marcada na lista)
          </label>
          <div className={styles.inline}>
            <label>
              Novo status
              <select name="status" defaultValue="blocked">
                {Object.entries(STATUS_LABELS).map(([key, label]) => (
                  <option key={key} value={key}>
                    {label}
                  </option>
                ))}
                <option value="network">Seguir o status padrão (só filiais marcadas)</option>
              </select>
            </label>
            <label>
              Motivo
              <ReasonInput place="product.status" required size={40} />
            </label>
            <button type="submit" disabled={statusPending}>
              Aplicar status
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
        Mudar o custo, a margem, o markup ou o preço na loja referência muda em todas as filiais; em outra filial, a mudança
        fica só nela. Entradas de nota, importações e a manutenção de produtos mudam todas as filiais. A margem é sobre o
        preço (preço = custo ÷ (1 − margem)) e o markup é sobre o custo (preço = custo × (1 + markup)): mudar a margem, o
        markup ou o custo recalcula o preço de venda, e mudar o preço de venda recalcula a margem e o markup. O preço
        fábrica e o PMC vêm do Catálogo, pelo estado de cada filial, divididos pelo fracionamento do código de barras
        principal (o do produto, quando o código não tem um próprio); o PMC digitado vale para todas as filiais do mesmo
        estado. A loja referência é escolhida em Empresas e filiais.
      </p>
    </div>
  );
}

/**
 * Coluna Status da planilha: a marcação para a ação de status, o status em vigor, de onde ele vem
 * e se o produto vende ali (com o aviso, quando há).
 */
function StatusCell({
  status,
  label,
  canStatus,
  formId,
  value,
  origin,
  sellable,
  notice,
}: {
  status: string;
  label: string;
  canStatus: boolean;
  formId: string;
  value: string;
  origin: string;
  sellable: boolean | null;
  notice: string | null;
}) {
  return (
    <td style={{ whiteSpace: "nowrap" }}>
      {canStatus && (
        <input
          type="checkbox"
          form={formId}
          name="branchIds"
          value={value}
          aria-label={`Marcar ${label}`}
          // Inativo só sai pela reativação, que pede a senha.
          disabled={status === "inactive"}
        />
      )}{" "}
      <span className={`${styles.badge} ${STATUS_STYLES[status] ?? ""}`}>{statusLabel(status)}</span>
      <small>{origin}</small>
      <small>{sellable ? "Vende" : "Não vende"}</small>
      {notice && <small className={styles.warning}>{noticeText(notice)}</small>}
    </td>
  );
}

/** Motivo da mudança, que vai para o histórico. Volta ao começo depois de salvar. */
function ReasonField({ form, label, done }: { form: string; label: string; done: ProductFormState }) {
  return (
    <ReasonInput
      place="product.price"
      form={form}
      size={18}
      style={REASON_FIELD}
      ariaLabel={label}
      resetOn={done.done && !done.error ? done : undefined}
    />
  );
}

function BranchPriceRow({
  productId,
  row,
  isReference,
  different,
  others,
  pricing,
  averageCost,
  showAverageCost,
  canPrice,
  status,
}: {
  productId: string;
  row: BranchRow;
  /** Loja referência: o que muda nela muda em todas as filiais. */
  isReference: boolean;
  /** Pratica preço diferente do da loja referência. */
  different: boolean;
  /** Na loja referência, as filiais com preço diferente, para o aviso antes de salvar. */
  others: BranchRow[];
  pricing: Pricing["branches"][number] | null;
  averageCost: string | null;
  showAverageCost: boolean;
  canPrice: boolean;
  /** Célula da coluna Status (a marcação aponta para o formulário de status). */
  status: ReactNode;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(savePriceRow, {});
  const form = `price-${row.branch_id}`;
  const editable = canPrice && (pricing?.can_edit ?? true);
  const cost = pricing?.reference_cost ?? null;
  const price = row.effective_price;
  const margin = shownMargin(price === null ? null : Number(price), cost, pricing?.margin_percent ?? null);
  const pmcName = `pmc-${row.state}|${row.pmc_region ?? ""}`;

  // Mudar a loja referência apaga o preço diferente das outras: a pessoa confirma sabendo quais.
  const submit = (event: FormEvent<HTMLFormElement>) => {
    const data = new FormData(event.currentTarget);
    if (others.length > 0 && data.get("price") !== data.get("was-price")) {
      const list = others.map((other) => `${other.branch_name}: ${moneyText(other.effective_price)}`).join("\n");
      const message =
        "Mudar o preço na loja referência muda em todas as filiais. Estas têm preço diferente e também vão mudar:\n\n" +
        `${list}\n\nSalvar em todas as filiais?`;
      if (!window.confirm(message)) {
        event.preventDefault();
        return;
      }
    }
    keepValues(action)(event);
  };

  return (
    <tr>
      <td style={{ whiteSpace: "nowrap" }}>
        {isReference ? <strong>{row.branch_name}</strong> : row.branch_name}
        {isReference && <small>Loja referência: muda todas</small>}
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
              placeholder="0,00"
              aria-label={`Custo de referência de ${row.branch_name}`}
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
        {editable ? (
          <>
            <input
              key={fieldText(margin)}
              form={form}
              name="margin"
              inputMode="decimal"
              size={6}
              style={PERCENT_FIELD}
              placeholder="35,00"
              aria-label={`Margem de ${row.branch_name}`}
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
        {editable ? (
          <input
            key={fieldText(markupOf(margin))}
            form={form}
            name="markup"
            inputMode="decimal"
            size={6}
            style={PERCENT_FIELD}
            placeholder="53,85"
            aria-label={`Markup de ${row.branch_name}`}
            onInput={() => recalculate(form, "markup")}
            onBlur={percentBlur}
            defaultValue={fieldText(markupOf(margin))}
          />
        ) : (
          percentText(markupOf(margin))
        )}
      </td>
      <td>
        {editable ? (
          <>
            <input
              key={fieldText(price)}
              form={form}
              name="price"
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder="0,00"
              aria-label={`Preço de venda de ${row.branch_name}`}
              onInput={() => recalculate(form, "price")}
              onBlur={moneyBlur}
              defaultValue={fieldText(price)}
            />
            <input form={form} type="hidden" name="was-price" value={fieldText(price)} />
          </>
        ) : (
          moneyText(price)
        )}
        {different && <small>Diferente da loja referência</small>}
        {row.above_pmc && <small className={styles.warning}>Acima do PMC</small>}
      </td>
      {/* Preço fábrica vem do Catálogo, por estado: só leitura. */}
      <td>{moneyText(row.factory_price)}</td>
      <td>
        {editable && row.state ? (
          <>
            <input
              key={fieldText(row.pmc)}
              form={form}
              name={pmcName}
              inputMode="decimal"
              size={9}
              style={NUMBER_FIELD}
              placeholder="0,00"
              aria-label={`PMC em ${row.branch_name}`}
              onBlur={moneyBlur}
              defaultValue={fieldText(row.pmc)}
            />
            <input form={form} type="hidden" name={`was-${pmcName}`} value={fieldText(row.pmc)} />
          </>
        ) : (
          moneyText(row.pmc)
        )}
      </td>
      {canPrice && (
        <td>{editable && <ReasonField form={form} label={`Motivo da mudança em ${row.branch_name}`} done={state} />}</td>
      )}
      {canPrice && (
        <td style={{ whiteSpace: "nowrap" }}>
          {editable && (
            <form id={form} action={action} onSubmit={submit} className={styles.inline}>
              <input type="hidden" name="productId" value={productId} />
              <input type="hidden" name="branchId" value={row.branch_id} />
              <button type="submit" disabled={pending}>
                {pending ? "Salvando..." : isReference ? "Salvar em todas" : "Salvar"}
              </button>
            </form>
          )}
          {state.done && !state.error && (
            <small className={styles.success} role="status">
              {isReference ? "Salvo em todas as filiais." : "Salvo nesta filial."}
            </small>
          )}
          <ErrorNotice error={state.error} />
        </td>
      )}
    </tr>
  );
}
