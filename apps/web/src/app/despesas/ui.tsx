"use client";

import { useActionState, useState } from "react";
import { METHOD_LABELS } from "../contas-a-pagar/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { cancelExpense, confirmExpenseAmount, createExpense, type ExpenseState, saveExpenseTaxes } from "./actions";
import {
  canCredit, centsInput, centsText, type ExpenseOptions, type ExpenseRow, type ExpenseTax, splitInstallments, TAX_KINDS, TAX_LABELS, taxCents,
  type TaxKind, toCents, toCentsOrZero, toHundredths, toRate,
} from "./format";
import { type DecimalPlaces, formatDecimalOnBlur, formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

const brl = (cents: number) => (cents / 100).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

interface Installment {
  dueDate: string;
  amount: string;
  /** Desconto, acréscimo e taxa de boleto da parcela (opcionais). */
  discount: string;
  surcharge: string;
  bankFee: string;
}

const ADJUSTMENT_FIELDS = [
  ["discount", "Desconto"],
  ["surcharge", "Acréscimo"],
  ["bankFee", "Taxa de boleto"],
] as const;
/** Desconto, acréscimo ou taxa digitado: vazio vale 0; null se inválido. */
const adjustmentCents = (raw: string) => (raw.trim() === "" ? 0 : toCentsOrZero(raw));

/** Lançamento da despesa: dados, parcelas (divididas por mês e ajustáveis), rateio e "já paga". */
export function ExpenseForm({ options, month }: { options: ExpenseOptions; month: string }) {
  const branches = options.branches.filter((branch) => branch.can_manage);
  const types = options.types.filter((type) => type.is_active);
  // Depois de lançar, os campos voltam ao começo (a rodada muda e o formulário é refeito).
  const [round, setRound] = useState(0);
  const [state, action, pending] = useActionState<ExpenseState, FormData>(async (previous, form) => {
    const result = await createExpense(previous, form);
    if (result.done) setRound((value) => value + 1);
    return result;
  }, {});
  if (branches.length === 0 || types.length === 0 || options.suppliers.length === 0) {
    return (
      <p className={styles.hint}>
        {branches.length === 0
          ? "Você não tem permissão para lançar despesas."
          : types.length === 0
            ? "Nenhum tipo de despesa ativo: ative ou crie um em Tipos de despesa."
            : "Nenhum fornecedor cadastrado: cadastre o fornecedor da despesa em Compras › Fornecedores."}
      </p>
    );
  }

  return (
    <form action={action} className={styles.stack}>
      <ExpenseFields key={round} options={options} month={month} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Lançando..." : "Lançar despesa"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

function ExpenseFields({ options, month }: { options: ExpenseOptions; month: string }) {
  const branches = options.branches.filter((branch) => branch.can_manage);
  const types = options.types.filter((type) => type.is_active);
  const [branch, setBranch] = useState(branches[0]?.id ?? "");
  const [amount, setAmount] = useState("");
  const [count, setCount] = useState("1");
  const [installments, setInstallments] = useState<Installment[]>([{ dueDate: options.today, amount: "", discount: "", surcharge: "", bankFee: "" }]);
  const [shared, setShared] = useState(false);
  const [percents, setPercents] = useState<Record<string, string>>({});
  const [paid, setPaid] = useState(false);

  const total = toCents(amount);
  const canPay = options.branches.find((item) => item.id === branch)?.can_pay ?? false;
  /** Refaz as parcelas iguais, mês a mês, a partir do primeiro vencimento (o desconto, o acréscimo e a taxa já digitados ficam). */
  const spread = (nextAmount: string, nextCount: string, firstDue: string) => {
    const cents = toCents(nextAmount);
    const size = Math.max(1, Math.min(120, Number.parseInt(nextCount, 10) || 1));
    const kept = (i: number) => ({
      discount: installments[i]?.discount ?? "",
      surcharge: installments[i]?.surcharge ?? "",
      bankFee: installments[i]?.bankFee ?? "",
    });
    setInstallments(
      cents === null
        ? Array.from({ length: size }, (_, i) => ({ dueDate: splitInstallments(size, size, firstDue)[i].dueDate, amount: "", ...kept(i) }))
        : splitInstallments(cents, size, firstDue).map((item, i) => ({ dueDate: item.dueDate, amount: centsInput(item.cents), ...kept(i) })),
    );
  };
  const firstDue = installments[0]?.dueDate || options.today;
  const installmentCents = installments.map((item) => toCents(item.amount));
  const installmentSum = installmentCents.reduce<number>((sum, cents) => sum + (cents ?? 0), 0);
  /** Valor a pagar de cada parcela (valor − desconto + acréscimo + taxa), em centavos; null se algo é inválido. */
  const dueCents = installments.map((item, i) => {
    const parts = [installmentCents[i], adjustmentCents(item.discount), adjustmentCents(item.surcharge), adjustmentCents(item.bankFee)];
    if (parts.some((part) => part === null)) return null;
    const [amountCents, discount, surcharge, bankFee] = parts as number[];
    return amountCents - discount + surcharge + bankFee;
  });
  const allocations = options.branches
    .map((item) => ({ branch: item.id, name: item.name, hundredths: toHundredths(percents[item.id] ?? "") }))
    .filter((item) => item.hundredths !== null);
  const percentSum = allocations.reduce((sum, item) => sum + (item.hundredths ?? 0), 0);

  return (
    <>
      <div className={styles.inline}>
        <label>
          Filial que paga
          <select name="branch" value={branch} onChange={(event) => setBranch(event.target.value)} required>
            {branches.map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Tipo
          <select name="type" required defaultValue="">
            <option value="" disabled>
              Escolha
            </option>
            {types.map((type) => (
              <option key={type.id} value={type.id}>
                {type.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Fornecedor
          <select name="supplier" required defaultValue="">
            <option value="" disabled>
              Escolha
            </option>
            {options.suppliers.map((supplier) => (
              <option key={supplier.id} value={supplier.id}>
                {supplier.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Mês de competência
          <input type="month" name="competence" defaultValue={month} required />
        </label>
      </div>
      <div className={styles.inline}>
        <label>
          Descrição (opcional)
          <input name="description" maxLength={200} size={36} />
        </label>
        <label>
          Nº do documento (opcional)
          <input name="document" maxLength={60} size={16} />
        </label>
        <label>
          Valor total
          <input
            name="amountText"
            inputMode="decimal"
            placeholder="0,00"
            size={12}
            required
            value={amount}
            onChange={(event) => {
              setAmount(event.target.value);
              spread(event.target.value, count, firstDue);
            }}
            onBlur={() => setAmount(formatDecimalText(amount, MONEY))}
          />
        </label>
        <label>
          Parcelas
          <input
            type="number"
            min={1}
            max={120}
            value={count}
            onChange={(event) => {
              setCount(event.target.value);
              spread(amount, event.target.value, firstDue);
            }}
            style={{ width: "5rem" }}
          />
        </label>
      </div>
      <input type="hidden" name="amount" value={total === null ? amount : centsText(total)} />

      <fieldset className={styles.fieldset}>
        <legend>Parcelas (cada uma vira um título no contas a pagar)</legend>
        {installments.map((item, index) => (
          <div key={index} className={styles.inline}>
            <label>
              {index + 1}º vencimento
              <input
                type="date"
                value={item.dueDate}
                required
                onChange={(event) => {
                  const value = event.target.value;
                  // Mudar o primeiro vencimento reposiciona os seguintes, mês a mês.
                  if (index === 0 && value) spread(amount, count, value);
                  else setInstallments(installments.map((row, i) => (i === index ? { ...row, dueDate: value } : row)));
                }}
              />
            </label>
            <label>
              Valor
              <input
                inputMode="decimal"
                size={12}
                value={item.amount}
                required
                onChange={(event) => setInstallments(installments.map((row, i) => (i === index ? { ...row, amount: event.target.value } : row)))}
                onBlur={() => setInstallments(installments.map((row, i) => (i === index ? { ...row, amount: formatDecimalText(row.amount, MONEY) } : row)))}
              />
            </label>
            {ADJUSTMENT_FIELDS.map(([field, label]) => (
              <label key={field}>
                {label}
                <input
                  inputMode="decimal"
                  size={8}
                  placeholder="0,00"
                  value={item[field]}
                  onChange={(event) => setInstallments(installments.map((row, i) => (i === index ? { ...row, [field]: event.target.value } : row)))}
                  onBlur={() => setInstallments(installments.map((row, i) => (i === index ? { ...row, [field]: formatDecimalText(row[field], MONEY) } : row)))}
                />
              </label>
            ))}
            {dueCents[index] !== null && dueCents[index] !== installmentCents[index] && (
              <span className={dueCents[index] > 0 ? styles.hint : styles.warning}>A pagar {brl(dueCents[index])}</span>
            )}
          </div>
        ))}
        <p className={styles.hint}>
          Desconto, acréscimo e taxa de boleto (opcionais) mudam só o valor a pagar da parcela, não o valor da despesa. Podem ser ajustados no
          Contas a pagar enquanto a parcela não tem baixa.
        </p>
        {total !== null && installmentSum !== total && (
          <p className={styles.warning}>
            As parcelas somam {brl(installmentSum)} e a despesa é de {brl(total)}.
          </p>
        )}
      </fieldset>
      <input
        type="hidden"
        name="installments"
        value={JSON.stringify(
          installments.map((item, i) => {
            // O que não deu para ler vai como foi digitado, e a API recusa com a mensagem certa.
            const adjustment = (raw: string) => {
              if (raw.trim() === "") return null;
              const cents = adjustmentCents(raw);
              return cents === null ? raw : centsText(cents);
            };
            return {
              dueDate: item.dueDate,
              amount: installmentCents[i] === null ? item.amount : centsText(installmentCents[i]),
              discount: adjustment(item.discount),
              surcharge: adjustment(item.surcharge),
              bankFee: adjustment(item.bankFee),
            };
          }),
        )}
      />

      <label className={styles.check}>
        <input type="checkbox" name="shared" checked={shared} onChange={(event) => setShared(event.target.checked)} />
        Ratear o custo entre filiais (sem rateio, o custo fica todo na filial que paga)
      </label>
      {shared && (
        <fieldset className={styles.fieldset}>
          <legend>Rateio (percentual de cada filial; deixe em branco as que não entram)</legend>
          <div className={styles.inline}>
            {options.branches.map((item) => (
              <label key={item.id}>
                {item.name} (%)
                <input
                  inputMode="decimal"
                  size={7}
                  placeholder="0"
                  value={percents[item.id] ?? ""}
                  onChange={(event) => setPercents({ ...percents, [item.id]: event.target.value })}
                  onBlur={() => setPercents({ ...percents, [item.id]: formatDecimalText(percents[item.id] ?? "", PERCENT) })}
                />
              </label>
            ))}
          </div>
          <p className={percentSum === 10000 ? styles.hint : styles.warning}>
            Soma: {(percentSum / 100).toLocaleString("pt-BR")}%{percentSum !== 10000 && " (precisa fechar 100%)"}
            {total !== null &&
              percentSum === 10000 &&
              ` · ${allocations.map((item) => `${item.name} ${brl(Math.round((total * (item.hundredths ?? 0)) / 10000))}`).join(", ")}`}
          </p>
          <input
            type="hidden"
            name="allocations"
            value={JSON.stringify(allocations.map((item) => ({ branch: item.branch, percent: ((item.hundredths ?? 0) / 100).toFixed(2) })))}
          />
        </fieldset>
      )}

      <details>
        <summary>Impostos (opcional)</summary>
        <TaxFields />
      </details>

      {canPay && (
        <label className={styles.check}>
          <input type="checkbox" name="paid" checked={paid} onChange={(event) => setPaid(event.target.checked)} />
          Já foi paga (as parcelas entram baixadas)
        </label>
      )}
      {canPay && paid && (
        <div className={styles.inline}>
          <label>
            Paga em
            <input type="date" name="paidOn" defaultValue={options.today} max={options.today} required />
          </label>
          <label>
            Forma
            <select name="method" defaultValue="pix">
              {Object.entries(METHOD_LABELS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
        </div>
      )}
    </>
  );
}

/** Cancelamento com motivo (só aparece sem parcela paga). */
export function CancelExpenseForm({ row }: { row: ExpenseRow }) {
  const [open, setOpen] = useState(false);
  const [state, action, pending] = useActionState<ExpenseState, FormData>(cancelExpense, {});
  if (!open) {
    return (
      <button type="button" onClick={() => setOpen(true)}>
        Cancelar despesa
      </button>
    );
  }
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={row.id} />
      <label>
        Motivo do cancelamento
        <ReasonInput place="expense.cancel" required size={30} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Cancelando..." : "Confirmar cancelamento"}
      </button>
      <button type="button" onClick={() => setOpen(false)}>
        Voltar
      </button>
      {state.error && <ErrorNotice error={state.error} />}
    </form>
  );
}

/** Confirma ou ajusta o valor (e o vencimento) da despesa programada, enquanto não há baixa. */
export function ConfirmAmountForm({ row }: { row: ExpenseRow }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(confirmExpenseAmount, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="id" value={row.id} />
      <label>
        Valor da fatura
        <input name="amount" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} required size={10} defaultValue={row.amount.toFixed(2).replace(".", ",")} />
      </label>
      <label>
        Vencimento
        <input type="date" name="dueDate" defaultValue={row.titles[0]?.due_date ?? ""} />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Gravando..." : row.amount_pending ? "Confirmar valor" : "Ajustar valor"}
      </button>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}

interface TaxDraft {
  base: string;
  rate: string;
  amount: string;
  creditable: boolean;
}

const draftOf = (tax?: ExpenseTax): TaxDraft => ({
  base: tax?.base === null || tax?.base === undefined ? "" : tax.base.toFixed(2).replace(".", ","),
  rate: tax?.rate === null || tax?.rate === undefined ? "" : String(tax.rate).replace(".", ","),
  amount: tax ? tax.amount.toFixed(2).replace(".", ",") : "",
  creditable: tax?.creditable ?? false,
});

/**
 * Impostos da despesa, um por linha. Com a base e a alíquota, o valor é calculado (e pode ser
 * corrigido). Só entra o imposto com valor. O resultado vai no campo escondido "taxes".
 */
export function TaxFields({ taxes = [] }: { taxes?: ExpenseTax[] }) {
  const [drafts, setDrafts] = useState<Record<TaxKind, TaxDraft>>(
    () => Object.fromEntries(TAX_KINDS.map((kind) => [kind, draftOf(taxes.find((tax) => tax.kind === kind))])) as Record<TaxKind, TaxDraft>,
  );
  const change = (kind: TaxKind, field: "base" | "rate" | "amount", value: string) => {
    const next = { ...drafts[kind], [field]: value };
    if (field !== "amount") {
      const base = toCentsOrZero(next.base);
      const rate = toRate(next.rate);
      if (base !== null && rate !== null) next.amount = centsInput(taxCents(base, rate));
    }
    setDrafts({ ...drafts, [kind]: next });
  };
  // Ao sair do campo: só o texto (o valor do imposto digitado à mão não é refeito).
  const formatTax = (kind: TaxKind, field: "base" | "rate" | "amount", places: DecimalPlaces) => {
    const text = formatDecimalText(drafts[kind][field], places);
    if (text !== drafts[kind][field]) setDrafts({ ...drafts, [kind]: { ...drafts[kind], [field]: text } });
  };
  const payload = TAX_KINDS.flatMap((kind) => {
    const draft = drafts[kind];
    if (draft.amount.trim() === "") return [];
    const amount = toCentsOrZero(draft.amount);
    const base = draft.base.trim() === "" ? null : toCentsOrZero(draft.base);
    const rate = draft.rate.trim() === "" ? null : toRate(draft.rate);
    return [{
      kind,
      // O que não deu para ler vai como foi digitado, e a API recusa com a mensagem certa.
      amount: amount === null ? draft.amount : centsText(amount),
      base: draft.base.trim() === "" ? null : base === null ? draft.base : centsText(base),
      rate: draft.rate.trim() === "" ? null : rate === null ? draft.rate : (rate / 10000).toFixed(4),
      creditable: canCredit(kind) && draft.creditable,
    }];
  });
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Imposto</th>
            <th>Base</th>
            <th>Alíquota (%)</th>
            <th>Valor</th>
            <th>Gera crédito</th>
          </tr>
        </thead>
        <tbody>
          {TAX_KINDS.map((kind) => (
            <tr key={kind}>
              <td>{TAX_LABELS[kind]}</td>
              <td>
                <input aria-label={`Base de ${TAX_LABELS[kind]}`} inputMode="decimal" size={10} placeholder="0,00" value={drafts[kind].base} onChange={(event) => change(kind, "base", event.target.value)} onBlur={() => formatTax(kind, "base", MONEY)} />
              </td>
              <td>
                <input aria-label={`Alíquota de ${TAX_LABELS[kind]}`} inputMode="decimal" size={6} placeholder="0" value={drafts[kind].rate} onChange={(event) => change(kind, "rate", event.target.value)} onBlur={() => formatTax(kind, "rate", PERCENT)} />
              </td>
              <td>
                <input aria-label={`Valor de ${TAX_LABELS[kind]}`} inputMode="decimal" size={10} placeholder="0,00" value={drafts[kind].amount} onChange={(event) => change(kind, "amount", event.target.value)} onBlur={() => formatTax(kind, "amount", MONEY)} />
              </td>
              <td>
                {canCredit(kind) ? (
                  <input
                    type="checkbox"
                    aria-label={`${TAX_LABELS[kind]} gera crédito`}
                    checked={drafts[kind].creditable}
                    onChange={(event) => setDrafts({ ...drafts, [kind]: { ...drafts[kind], creditable: event.target.checked } })}
                  />
                ) : (
                  <small className={styles.hint}>retenção</small>
                )}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
      <input type="hidden" name="taxes" value={JSON.stringify(payload)} />
    </div>
  );
}

/** Informa ou corrige os impostos de uma despesa já lançada. */
export function TaxesForm({ row }: { row: ExpenseRow }) {
  const [state, action, pending] = useActionState<ExpenseState, FormData>(saveExpenseTaxes, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={row.id} />
      <TaxFields taxes={row.taxes} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : "Gravar impostos"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}
