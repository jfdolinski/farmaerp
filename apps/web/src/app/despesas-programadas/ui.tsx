"use client";

import { useActionState, useState } from "react";
import { type ExpenseState, saveExpenseSchedule } from "../despesas/actions";
import { type ExpenseOptions, type ExpenseSchedule, toHundredths } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { formatDecimalOnBlur, formatDecimalText, MONEY, PERCENT } from "../shell/decimal-field";

/** Cria ou altera uma programação: quem paga, a quem, quando vence, quanto e como rateia. */
export function ScheduleForm({
  options,
  schedule,
  month,
  preset,
}: {
  options: ExpenseOptions;
  schedule?: ExpenseSchedule;
  month: string;
  /** Tipo e filial já escolhidos numa programação nova (implantação de filiais). */
  preset?: { type: string; branch: string };
}) {
  const branches = options.branches.filter((branch) => branch.can_configure);
  // O tipo desativado continua na programação que já o usa.
  const types = options.types.filter((type) => type.is_active || type.id === schedule?.type_id);
  const [state, action, pending] = useActionState<ExpenseState, FormData>(saveExpenseSchedule, {});
  const [shared, setShared] = useState((schedule?.allocations.length ?? 0) > 0);
  const [percents, setPercents] = useState<Record<string, string>>(
    Object.fromEntries((schedule?.allocations ?? []).map((item) => [item.branch_id, String(item.percent).replace(".", ",")])),
  );
  const allocations = options.branches
    .map((item) => ({ branch: item.id, hundredths: toHundredths(percents[item.id] ?? "") }))
    .filter((item) => item.hundredths !== null);
  const percentSum = allocations.reduce((sum, item) => sum + (item.hundredths ?? 0), 0);

  if (branches.length === 0 || types.length === 0 || options.suppliers.length === 0) {
    return (
      <p className={styles.hint}>
        {branches.length === 0
          ? "Você não tem permissão para programar despesas."
          : types.length === 0
            ? "Nenhum tipo de despesa ativo: ative ou crie um em Tipos de despesa."
            : "Nenhum fornecedor cadastrado: cadastre o fornecedor em Compras › Fornecedores."}
      </p>
    );
  }
  return (
    <form action={action} className={styles.stack}>
      {schedule && <input type="hidden" name="id" value={schedule.id} />}
      <div className={styles.inline}>
        <label>
          Tipo
          <select name="type" required defaultValue={schedule?.type_id ?? preset?.type ?? ""}>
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
          Filial que paga
          <select name="branch" required defaultValue={schedule?.branch_id ?? preset?.branch ?? branches[0].id}>
            {branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Fornecedor
          <select name="supplier" required defaultValue={schedule?.supplier_id ?? ""}>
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
          Descrição (opcional)
          <input name="description" maxLength={200} size={28} defaultValue={schedule?.description ?? ""} />
        </label>
      </div>
      <div className={styles.inline}>
        <label>
          Dia do vencimento
          <input type="number" name="dueDay" min={1} max={31} required defaultValue={schedule?.due_day ?? 10} style={{ width: "5rem" }} />
        </label>
        <label>
          Valor
          <input name="amount" inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} required size={12} placeholder="0,00" defaultValue={schedule ? schedule.amount.toFixed(2).replace(".", ",") : ""} />
        </label>
        <label>
          O valor é
          <select name="amountKind" defaultValue={schedule?.amount_kind ?? "fixed"}>
            <option value="fixed">Fixo (a despesa nasce pronta)</option>
            <option value="variable">Variável (nasce estimado, a confirmar)</option>
          </select>
        </label>
        <label>
          A partir de
          <input type="month" name="startsOn" required defaultValue={schedule?.starts_on ?? month} />
        </label>
        <label>
          Até (opcional)
          <input type="month" name="endsOn" defaultValue={schedule?.ends_on ?? ""} />
        </label>
        {schedule && (
          <label>
            Situação
            <select name="isActive" defaultValue={String(schedule.is_active)}>
              <option value="true">Ativa</option>
              <option value="false">Desativada</option>
            </select>
          </label>
        )}
      </div>
      <label>
        E-mail de quem manda a fatura (opcional)
        <input type="email" name="senderEmail" maxLength={254} size={36} placeholder="faturas@fornecedor.com.br" defaultValue={schedule?.sender_email ?? ""} />
        <small className={styles.hint}>
          {" "}
          Quando a fatura chegar deste endereço na caixa de e-mail da filial que paga, os anexos ficam guardados na despesa e o valor e o
          vencimento se atualizam sozinhos.
        </small>
      </label>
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
          </p>
          <input
            type="hidden"
            name="allocations"
            value={JSON.stringify(allocations.map((item) => ({ branch: item.branch, percent: ((item.hundredths ?? 0) / 100).toFixed(2) })))}
          />
        </fieldset>
      )}
      <p className={styles.hint}>
        Ao salvar, a despesa do mês atual já é lançada, mesmo com o vencimento passado. Se ela já foi paga, comece pelo mês que vem.
      </p>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : schedule ? "Salvar programação" : "Criar programação"}
        </button>
      </div>
      {state.error && <ErrorNotice error={state.error} />}
      {state.done && !pending && <p className={styles.success}>{state.done}</p>}
    </form>
  );
}
