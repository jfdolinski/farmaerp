"use client";

import Link from "next/link";
import { startTransition, useActionState, useState } from "react";
import { METHOD_LABELS } from "../contas-a-pagar/format";
import type { PaymentCode } from "../contas-a-pagar/payment-code";
import { PaymentCodeField } from "../contas-a-pagar/payment-code-field";
import { ErrorNotice } from "../error-notice";
import { formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";
import styles from "../terminais/page.module.css";
import { createExpense, type ExpenseState } from "./actions";
import {
  centsInput, centsText, type ExpenseOptions, installmentNumber, type InstallmentPlan, MAX_INSTALLMENTS, planInstallments, toCents, toCentsOrZero,
  toHundredths,
} from "./format";
import { TaxFields } from "./ui";

const brl = (cents: number) => (cents / 100).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

interface Installment {
  /** Qual parcela é, no carnê ou no financiamento (a 5 de 48). */
  position: number;
  dueDate: string;
  amount: string;
  /** Número digitado; null acompanha o documento e a parcela ("NF 10 3/12"). */
  number: string | null;
  /** Desconto, acréscimo e taxa de boleto da parcela (opcionais). */
  discount: string;
  surcharge: string;
  bankFee: string;
  /** Código de barras; o da primeira é o campo do alto da tela. */
  code: string;
}

/** O que gera a lista das parcelas. */
interface Plan {
  amount: string;
  dueDate: string;
  mode: InstallmentPlan["mode"];
  from: string;
  total: string;
  /** Vazio vale todo mês no mesmo dia. */
  everyDays: string;
  document: string;
}

const ADJUSTMENT_FIELDS = [
  ["discount", "Desconto"],
  ["surcharge", "Acréscimo"],
  ["bankFee", "Taxa de boleto"],
] as const;
/** Desconto, acréscimo ou taxa digitado: vazio vale 0; null se inválido. */
const adjustmentCents = (raw: string) => (raw.trim() === "" ? 0 : toCentsOrZero(raw));
const whole = (raw: string, fallback: number) => Math.max(1, Number.parseInt(raw, 10) || fallback);
const totalOf = (plan: Plan) => whole(plan.total, 1);
const fromOf = (plan: Plan) => Math.min(whole(plan.from, 1), totalOf(plan));

/** Refaz as parcelas pelo plano; número, código e ajustes já digitados ficam na mesma posição da lista. */
function rowsOf(plan: Plan, previous: Installment[]): Installment[] {
  const cents = toCents(plan.amount);
  return planInstallments({
    mode: plan.mode, cents: cents ?? 0, from: fromOf(plan), total: totalOf(plan), firstDue: plan.dueDate,
    everyDays: plan.everyDays === "" ? null : whole(plan.everyDays, 30),
  }).map((item, i) => {
    const old = previous[i];
    return {
      position: item.position,
      dueDate: item.dueDate,
      amount: cents === null ? "" : centsInput(item.cents),
      number: old?.number ?? null,
      discount: old?.discount ?? "",
      surcharge: old?.surcharge ?? "",
      bankFee: old?.bankFee ?? "",
      code: old?.code ?? "",
    };
  });
}

/**
 * Lançamento de uma conta: o código do boleto preenche o que traz, o gerador monta as parcelas e cada
 * uma vira um título no contas a pagar. É o "Novo título" do contas a pagar ([payable]) e o lançamento
 * da tela de Despesas.
 */
export function ExpenseForm({ options, payable = false }: { options: ExpenseOptions; payable?: boolean }) {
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
            : "Nenhum fornecedor cadastrado: cadastre quem cobra em Compras › Fornecedores."}
      </p>
    );
  }

  return (
    <form
      className={styles.stack}
      onSubmit={(event) => {
        // Sem o "action" do formulário: ele limparia as listas de escolha quando o envio volta com erro.
        event.preventDefault();
        const form = new FormData(event.currentTarget);
        startTransition(() => action(form));
      }}
    >
      {payable && <input type="hidden" name="payable" value="true" />}
      <ExpenseFields key={round} options={options} payable={payable} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Lançando..." : payable ? "Lançar no contas a pagar" : "Lançar despesa"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && (
        <p className={styles.success}>
          {state.done} {payable && <Link href="/contas-a-pagar">Ver no contas a pagar</Link>}
        </p>
      )}
    </form>
  );
}

function ExpenseFields({ options, payable }: { options: ExpenseOptions; payable: boolean }) {
  const branches = options.branches.filter((branch) => branch.can_manage);
  const types = options.types.filter((type) => type.is_active);
  const [branch, setBranch] = useState(branches[0]?.id ?? "");
  const [type, setType] = useState("");
  const [supplier, setSupplier] = useState("");
  // O plano e a lista mudam juntos: a leitura do código termina depois, sem perder o que foi digitado enquanto isso.
  const [{ plan, rows }, setForm] = useState<{ plan: Plan; rows: Installment[] }>(() => {
    const start: Plan = { amount: "", dueDate: options.today, mode: payable ? "repeat" : "split", from: "1", total: "1", everyDays: "", document: "" };
    return { plan: start, rows: rowsOf(start, []) };
  });
  const [shared, setShared] = useState(false);
  const [percents, setPercents] = useState<Record<string, string>>({});
  const [paid, setPaid] = useState(false);

  const canPay = options.branches.find((item) => item.id === branch)?.can_pay ?? false;
  const many = rows.length > 1;
  const change = (changes: Partial<Plan>) =>
    setForm((current) => {
      const next = { ...current.plan, ...changes };
      return { plan: next, rows: rowsOf(next, current.rows) };
    });
  const changeRow = (index: number, changes: Partial<Installment>) =>
    setForm((current) => ({ ...current, rows: current.rows.map((row, i) => (i === index ? { ...row, ...changes } : row)) }));

  /** O código do alto preenche o valor e o vencimento da primeira parcela, e o resto da lista vem dela. */
  const readMain = (code: PaymentCode) => {
    change({
      ...(code.amount === null ? {} : { amount: centsInput(Math.round(code.amount * 100)), mode: "repeat" as const }),
      ...(code.due_date === null ? {} : { dueDate: code.due_date }),
    });
    // Só o que ainda não foi escolhido, e se continua na lista.
    if (code.suggestion) {
      const { supplier_id, type_id } = code.suggestion;
      if (options.suppliers.some((item) => item.id === supplier_id)) setSupplier((current) => current || supplier_id);
      if (types.some((item) => item.id === type_id)) setType((current) => current || type_id);
    }
  };
  /** O código de uma parcela do carnê acerta o valor e o vencimento só dela. */
  const readRow = (index: number, code: PaymentCode) =>
    changeRow(index, {
      code: code.line,
      ...(code.amount === null ? {} : { amount: centsInput(Math.round(code.amount * 100)) }),
      ...(code.due_date === null ? {} : { dueDate: code.due_date }),
    });

  const typed = toCents(plan.amount);
  const rowCents = rows.map((row) => toCents(row.amount));
  const rowSum = rowCents.reduce<number>((sum, cents) => sum + (cents ?? 0), 0);
  // Dividindo, as parcelas precisam fechar o total digitado; repetindo, o total é a soma delas.
  const total = plan.mode === "split" ? typed : rowCents.some((cents) => cents === null) ? null : rowSum;
  /** Valor a pagar de cada parcela (valor − desconto + acréscimo + taxa), em centavos; null se algo é inválido. */
  const dueCents = rows.map((row, i) => {
    const parts = [rowCents[i], adjustmentCents(row.discount), adjustmentCents(row.surcharge), adjustmentCents(row.bankFee)];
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
      <PaymentCodeField
        label="Código de barras do boleto (opcional)"
        value={rows[0].code}
        onChange={(code) => changeRow(0, { code })}
        onRead={readMain}
        autoFocus={payable}
      />
      <div className={styles.inline}>
        <label>
          {many ? (plan.mode === "split" ? "Valor total da compra" : "Valor de cada parcela") : "Valor"}
          <input
            name="amountText"
            inputMode="decimal"
            placeholder="0,00"
            size={12}
            required
            value={plan.amount}
            onChange={(event) => change({ amount: event.target.value })}
            onBlur={() => setForm((current) => ({ ...current, plan: { ...current.plan, amount: formatDecimalText(current.plan.amount, MONEY) } }))}
          />
        </label>
        <label>
          {many ? `Vencimento da parcela ${fromOf(plan)}` : "Vencimento"}
          <input type="date" required value={plan.dueDate} onChange={(event) => event.target.value && change({ dueDate: event.target.value })} />
        </label>
        <label>
          Fornecedor
          <select name="supplier" required value={supplier} onChange={(event) => setSupplier(event.target.value)}>
            <option value="">
              Escolha
            </option>
            {options.suppliers.map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Tipo de despesa
          <select name="type" required value={type} onChange={(event) => setType(event.target.value)}>
            <option value="">
              Escolha
            </option>
            {types.map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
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
      </div>
      <div className={styles.inline}>
        <label>
          Nº do documento (opcional)
          <input name="document" maxLength={60} size={16} value={plan.document} onChange={(event) => change({ document: event.target.value })} />
        </label>
        <label>
          Descrição (opcional)
          <input name="description" maxLength={200} size={48} />
        </label>
      </div>
      <input type="hidden" name="amount" value={total === null ? plan.amount : centsText(total)} />

      <fieldset className={styles.fieldset} style={{ minWidth: 0 }}>
        <legend>Parcelas</legend>
        <div className={styles.stack}>
          <div className={styles.inline}>
            <label>
              Este boleto é a parcela
              <input type="number" min={1} max={totalOf(plan)} value={plan.from} onChange={(event) => change({ from: event.target.value })} style={{ width: "6rem" }} />
            </label>
            <label>
              de um total de
              <input type="number" min={1} max={999} value={plan.total} onChange={(event) => change({ total: event.target.value })} style={{ width: "6rem" }} />
            </label>
            {many && (
              <>
                <label>
                  O valor informado
                  <select value={plan.mode} onChange={(event) => change({ mode: event.target.value === "split" ? "split" : "repeat" })}>
                    <option value="repeat">se repete em cada parcela</option>
                    <option value="split">é o total, para dividir</option>
                  </select>
                </label>
                <label>
                  Vencimentos
                  <select value={plan.everyDays === "" ? "month" : "days"} onChange={(event) => change({ everyDays: event.target.value === "days" ? "30" : "" })}>
                    <option value="month">todo mês, no mesmo dia</option>
                    <option value="days">a cada tantos dias</option>
                  </select>
                </label>
                {plan.everyDays !== "" && (
                  <label>
                    Dias
                    <input type="number" min={1} max={365} value={plan.everyDays} onChange={(event) => change({ everyDays: event.target.value || "1" })} style={{ width: "6rem" }} />
                  </label>
                )}
              </>
            )}
          </div>
          {fromOf(plan) > 1 && (
            <p className={styles.hint}>
              Entram as parcelas de {fromOf(plan)} a {rows.at(-1)?.position}; as anteriores não são lançadas.
            </p>
          )}
          {totalOf(plan) - fromOf(plan) + 1 > MAX_INSTALLMENTS && (
            <p className={styles.warning}>
              Cada lançamento aceita até {MAX_INSTALLMENTS} parcelas: esta vai até a {rows.at(-1)?.position}. Lance as outras depois, começando da seguinte.
            </p>
          )}
          {many && <p className={styles.hint}>Confira a lista antes de lançar. Com um carnê, passe o leitor no código de cada parcela: ele acerta o valor e o vencimento dela.</p>}
          <div className={many ? styles.tableWrap : undefined}>
            <table>
              <thead>
                <tr>
                  {many && (
                    <>
                      <th>Parcela</th>
                      <th>Vencimento</th>
                      <th>Valor</th>
                      <th>Código de barras</th>
                    </>
                  )}
                  <th>Número do título</th>
                  {ADJUSTMENT_FIELDS.map(([field, label]) => (
                    <th key={field}>{label}</th>
                  ))}
                  <th>A pagar</th>
                </tr>
              </thead>
              <tbody>
                {rows.map((row, index) => (
                  <tr key={index}>
                    {many && (
                      <>
                        <td>
                          {row.position}/{totalOf(plan)}
                        </td>
                        <td>
                          <input
                            type="date"
                            aria-label={`Vencimento da parcela ${row.position}`}
                            value={row.dueDate}
                            required
                            onChange={(event) => event.target.value && changeRow(index, { dueDate: event.target.value })}
                          />
                        </td>
                        <td>
                          <input
                            inputMode="decimal"
                            aria-label={`Valor da parcela ${row.position}`}
                            size={10}
                            value={row.amount}
                            required
                            onChange={(event) => changeRow(index, { amount: event.target.value })}
                            onBlur={(event) => changeRow(index, { amount: formatDecimalText(event.target.value, MONEY) })}
                          />
                        </td>
                        <td>
                          {index === 0 ? (
                            <span className={styles.hint}>{row.code || "O do alto da tela"}</span>
                          ) : (
                            <PaymentCodeField
                              compact
                              label={`Código de barras da parcela ${row.position}`}
                              value={row.code}
                              onChange={(code) => changeRow(index, { code })}
                              onRead={(code) => readRow(index, code)}
                            />
                          )}
                        </td>
                      </>
                    )}
                    <td>
                      <input
                        aria-label={`Número do título da parcela ${row.position}`}
                        size={14}
                        maxLength={60}
                        value={row.number ?? installmentNumber(plan.document, row.position, totalOf(plan))}
                        onChange={(event) => changeRow(index, { number: event.target.value })}
                      />
                    </td>
                    {ADJUSTMENT_FIELDS.map(([field, label]) => (
                      <td key={field}>
                        <input
                          inputMode="decimal"
                          aria-label={`${label} da parcela ${row.position}`}
                          size={8}
                          placeholder="0,00"
                          value={row[field]}
                          onChange={(event) => changeRow(index, { [field]: event.target.value })}
                          onBlur={(event) => changeRow(index, { [field]: formatDecimalText(event.target.value, MONEY) })}
                        />
                      </td>
                    ))}
                    <td className={dueCents[index] !== null && dueCents[index] <= 0 ? styles.warning : undefined}>
                      {dueCents[index] === null ? "—" : brl(dueCents[index])}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          {many && (
            <p>
              {rows.length} parcelas, somando <strong>{brl(rowSum)}</strong>
            </p>
          )}
          {plan.mode === "split" && typed !== null && rowSum !== typed && (
            <p className={styles.warning}>
              As parcelas somam {brl(rowSum)} e o total informado é de {brl(typed)}.
            </p>
          )}
        </div>
      </fieldset>
      <input
        type="hidden"
        name="installments"
        value={JSON.stringify(
          rows.map((row, i) => {
            // O que não deu para ler vai como foi digitado, e a API recusa com a mensagem certa.
            const adjustment = (raw: string) => {
              if (raw.trim() === "") return null;
              const cents = adjustmentCents(raw);
              return cents === null ? raw : centsText(cents);
            };
            return {
              dueDate: row.dueDate,
              amount: rowCents[i] === null ? row.amount : centsText(rowCents[i]),
              number: (row.number ?? installmentNumber(plan.document, row.position, totalOf(plan))).trim() || null,
              discount: adjustment(row.discount),
              surcharge: adjustment(row.surcharge),
              bankFee: adjustment(row.bankFee),
              barcode: row.code.trim() || null,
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
        <label>
          Mês dos créditos tributários (em branco: o do primeiro vencimento)
          <input type="month" name="competence" />
        </label>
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
