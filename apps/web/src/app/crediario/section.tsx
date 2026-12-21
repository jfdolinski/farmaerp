import { apiFetch } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { brl, dateTimeText, PAYMENT_LABELS } from "../vendas/labels";
import { DependentToggle, LimitForm, OpenCreditForm, Policy, StatusForm, Terms, TermsForm } from "./ui";
import { DebitForm, OpenInstallments } from "./installments";
import styles from "../terminais/page.module.css";

interface Summary {
  principal_open: number;
  charges_open: number;
  total_open: number;
  available: number;
  overdue_principal: number;
  oldest_due: string | null;
  overdue_days: number;
  blocked_by_overdue: boolean;
}

interface CreditReceipt {
  id: string;
  received_at: string;
  branch_name: string;
  received_by_name: string;
  total: number;
  waived_fee: number;
  waived_interest: number;
  discount: number;
  rounding: number;
  paid: number;
  excess: number;
  waive_released_by_name: string | null;
  discount_released_by_name: string | null;
  rounding_released_by_name: string | null;
  due_dates: { installment_id: string; number: number; old_due_date: string; new_due_date: string }[];
}

interface CreditDetail {
  account: null | {
    id: string;
    home_branch_name: string;
    credit_limit: number;
    status: "active" | "blocked";
    terms: Terms;
  };
  can_open?: boolean;
  suggested_limits?: { branch_id: string; branch_name: string; suggested_limit: number }[];
  can_manage?: boolean;
  can_change_due?: boolean;
  can_renegotiate?: boolean;
  can_debit?: boolean;
  /** Hoje em São Paulo (AAAA-MM-DD), como o banco conta os vencimentos. */
  today?: string;
  policy?: Policy;
  summary?: Summary;
  suggested_limit?: number;
  installments?: {
    id: string;
    sale_id: string;
    sale_code: string;
    /** Venda do sistema anterior (importada): não tem página de venda. */
    legacy?: boolean;
    /** Origem: venda, sistema anterior, reparcelamento ou débito avulso. */
    source?: "sale" | "legacy" | "renegotiation" | "debit";
    operation_reason?: string | null;
    /** Quitada por um reparcelamento (não foi paga no caixa). */
    renegotiated?: boolean | null;
    sold_at: string;
    branch_name: string;
    dependent_name: string | null;
    number: number;
    count: number;
    due_date: string;
    amount: number;
    paid_principal: number;
    paid_charges: number;
    /** Abatido sem dinheiro: desconto, arredondamento e multa e juros retirados no recebimento. */
    abated?: number;
    position: { fee: number; interest: number; principal: number } | null;
  }[];
  payments?: {
    id: string;
    received_at: string;
    branch_name: string;
    received_by_name: string;
    method: string;
    amount: number;
    excess: number;
    fee: number;
    interest: number;
    principal: number;
  }[];
  /** Recebimentos por produto: o que foi abatido, quem liberou e os vencimentos que mudaram. */
  receipts?: CreditReceipt[];
  events?: {
    kind: string;
    old_limit: number | null;
    new_limit: number | null;
    suggested_limit: number | null;
    detail: Partial<Terms> & Record<string, unknown>;
    reason: string | null;
    changed_by_name: string;
    created_at: string;
  }[];
  dependents?: { id: string; name: string; relationship: string; credit_allowed: boolean }[];
}

/** Data (AAAA-MM-DD) no formato do Brasil, sem passar por fuso. */
export const dayText = (value: string) => value.split("-").reverse().join("/");

export function termsText(terms: Pick<Terms, "due_mode" | "closing_day" | "due_day" | "interval_days">) {
  return terms.due_mode === "closing"
    ? `fatura mensal: fecha no dia ${terms.closing_day} e vence no dia ${terms.due_day}`
    : `dias corridos: a cada ${terms.interval_days} dias da compra`;
}

function eventText(event: NonNullable<CreditDetail["events"]>[number]) {
  switch (event.kind) {
    case "opened":
      return `Crediário aberto com limite de ${brl(event.new_limit)} (sugerido ${brl(event.suggested_limit)})`;
    case "limit":
      return `Limite de ${brl(event.old_limit)} para ${brl(event.new_limit)} (sugerido ${brl(event.suggested_limit)})`;
    case "blocked":
      return "Bloqueado para novas compras";
    case "unblocked":
      return "Liberado para novas compras";
    case "terms":
      return `Vencimentos: ${event.detail.own ? termsText(event.detail as Terms) : "padrão da filial"}`;
    case "due_date":
      return `Vencimento da parcela ${event.detail.number} de ${dayText(String(event.detail.old_due_date))} para ${dayText(String(event.detail.new_due_date))}`;
    case "renegotiation":
      return `Reparcelamento: ${event.detail.old_count} ${event.detail.old_count === 1 ? "parcela" : "parcelas"} (${brl(event.detail.original_total as number)} no dia) em ${event.detail.new_count} de novo, total ${brl(event.detail.total as number)}`;
    case "debit":
      return `Débito avulso de ${brl(event.detail.amount as number)} com vencimento em ${dayText(String(event.detail.due_date))}`;
    default:
      return event.kind;
  }
}

/** Valor abatido no recebimento e quem liberou, quando passou do limite de quem recebeu. */
function Abated({ value, releasedBy }: { value: number; releasedBy: string | null }) {
  if (value === 0) return <>—</>;
  return (
    <>
      {brl(value)}
      {releasedBy && <small className={styles.hint}> · liberado por {releasedBy}</small>}
    </>
  );
}

/** Crediário na ficha do cliente. Some para quem não vê o crediário. */
export async function CreditSection({ customerId }: { customerId: string }) {
  const result = await apiFetch<CreditDetail>(`/admin/credit/customers/${encodeURIComponent(customerId)}`);
  if (!result.ok) {
    return (
      <section className={styles.card}>
        <h2>Crediário</h2>
        <ErrorNotice error={result.error} />
      </section>
    );
  }
  const credit = result.data;
  const account = credit.account;
  if (!account) {
    if (!credit.can_open) return null;
    return (
      <section className={styles.card}>
        <h2>Crediário</h2>
        <p className={styles.hint}>Este cliente ainda não tem crediário.</p>
        <OpenCreditForm customerId={customerId} branches={credit.suggested_limits ?? []} />
      </section>
    );
  }
  const summary = credit.summary!;
  const canManage = Boolean(credit.can_manage);
  const installments = credit.installments ?? [];
  const open = installments.filter((i) => i.position);
  const paid = installments.filter((i) => !i.position && !i.renegotiated);
  const renegotiated = installments.filter((i) => !i.position && i.renegotiated);
  // Só os recebimentos com algo além do dinheiro: abatimento ou vencimento mudado.
  const adjusted = (credit.receipts ?? []).filter(
    (r) => r.waived_fee + r.waived_interest + r.discount + r.rounding > 0 || r.due_dates.length > 0,
  );
  const today = credit.today ?? new Date().toISOString().slice(0, 10);

  return (
    <section className={styles.card}>
      <h2>Crediário</h2>
      <p>
        {account.status === "blocked" ? (
          <strong className={styles.warning}>Bloqueado para novas compras. </strong>
        ) : summary.blocked_by_overdue ? (
          <strong className={styles.warning}>
            Compras bloqueadas: parcela vencida há {summary.overdue_days} dias (limite da filial:{" "}
            {credit.policy?.block_after_days} dias).{" "}
          </strong>
        ) : null}
        Limite {brl(account.credit_limit)} · em aberto {brl(summary.principal_open)}
        {summary.charges_open > 0 && <> + encargos {brl(summary.charges_open)}</>} · disponível {brl(summary.available)}
        {summary.overdue_principal > 0 && (
          <span className={styles.warning}>
            {" "}
            · vencido {brl(summary.overdue_principal)} desde {dayText(summary.oldest_due!)}
          </span>
        )}
      </p>
      <p className={styles.hint}>
        Filial da conta: {account.home_branch_name} · vencimentos {account.terms.own ? "próprios" : "da filial"} (
        {termsText(account.terms)}) · multa {credit.policy?.late_fee_percent}% e juros de{" "}
        {credit.policy?.monthly_interest_percent}% ao mês.
      </p>
      {canManage && (
        <>
          <LimitForm accountId={account.id} customerId={customerId} current={account.credit_limit} suggested={credit.suggested_limit ?? 0} />
          <StatusForm accountId={account.id} customerId={customerId} status={account.status} />
          <TermsForm accountId={account.id} customerId={customerId} terms={account.terms} />
        </>
      )}

      <h3>Parcelas em aberto</h3>
      <OpenInstallments
        accountId={account.id}
        customerId={customerId}
        today={today}
        items={open.map((item) => ({ ...item, position: item.position! }))}
        canChangeDue={Boolean(credit.can_change_due)}
        canRenegotiate={Boolean(credit.can_renegotiate)}
      />
      {credit.can_debit && <DebitForm accountId={account.id} customerId={customerId} today={today} />}

      <details className={styles.reason}>
        <summary>Recebimentos ({credit.payments?.length ?? 0})</summary>
        {(credit.payments ?? []).length === 0 && <p className={styles.hint}>Nenhum recebimento.</p>}
        {(credit.payments ?? []).length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>Loja e quem recebeu</th>
                  <th>Forma</th>
                  <th>Valor</th>
                  <th>Parcelas</th>
                  <th>Multa e juros</th>
                </tr>
              </thead>
              <tbody>
                {credit.payments!.map((payment) => (
                  <tr key={payment.id}>
                    <td>{dateTimeText(payment.received_at)}</td>
                    <td>
                      {payment.branch_name}
                      <small className={styles.hint}> · {payment.received_by_name}</small>
                    </td>
                    <td>{PAYMENT_LABELS[payment.method] ?? payment.method}</td>
                    <td>
                      {brl(payment.amount)}
                      {payment.excess > 0 && <small className={styles.warning}> · {brl(payment.excess)} a mais</small>}
                    </td>
                    <td>{brl(payment.principal)}</td>
                    <td>{brl(payment.fee + payment.interest)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </details>

      {adjusted.length > 0 && (
        <details className={styles.reason}>
          <summary>Descontos, retiradas e vencimentos mudados no caixa ({adjusted.length})</summary>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>Loja e quem recebeu</th>
                  <th>Devido</th>
                  <th>Multa e juros retirados</th>
                  <th>Desconto</th>
                  <th>Arredondamento</th>
                  <th>Pago</th>
                  <th>Vencimento</th>
                </tr>
              </thead>
              <tbody>
                {adjusted.map((receipt) => (
                  <tr key={receipt.id}>
                    <td>{dateTimeText(receipt.received_at)}</td>
                    <td>
                      {receipt.branch_name}
                      <small className={styles.hint}> · {receipt.received_by_name}</small>
                    </td>
                    <td>{brl(receipt.total)}</td>
                    <td>
                      <Abated value={receipt.waived_fee + receipt.waived_interest} releasedBy={receipt.waive_released_by_name} />
                    </td>
                    <td>
                      <Abated value={receipt.discount} releasedBy={receipt.discount_released_by_name} />
                    </td>
                    <td>
                      <Abated value={receipt.rounding} releasedBy={receipt.rounding_released_by_name} />
                    </td>
                    <td>{brl(receipt.paid)}</td>
                    <td>
                      {receipt.due_dates.length === 0
                        ? "—"
                        : receipt.due_dates.map((change) => (
                            <div key={change.installment_id}>
                              Parcela {change.number}: {dayText(change.old_due_date)} → {dayText(change.new_due_date)}
                            </div>
                          ))}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}

      {paid.length > 0 && (
        <details className={styles.reason}>
          <summary>Parcelas pagas ({paid.length})</summary>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Vencimento</th>
                  <th>Compra</th>
                  <th>Parcela</th>
                  <th>Valor</th>
                  <th>Encargos pagos</th>
                  <th>Abatido</th>
                </tr>
              </thead>
              <tbody>
                {paid.map((item) => (
                  <tr key={item.id}>
                    <td>{dayText(item.due_date)}</td>
                    <td>
                      {(item.source ?? (item.legacy ? "legacy" : "sale")) === "sale" ? (
                        <a href={`/vendas/${item.sale_id}`}>{item.sale_code}</a>
                      ) : (
                        <span title={item.operation_reason ?? "Venda do sistema anterior"}>{item.sale_code}</span>
                      )}
                    </td>
                    <td>
                      {item.number} de {item.count}
                    </td>
                    <td>{brl(item.amount)}</td>
                    <td>{brl(item.paid_charges)}</td>
                    <td>{item.abated ? brl(item.abated) : "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}

      {renegotiated.length > 0 && (
        <details className={styles.reason}>
          <summary>Parcelas reparceladas ({renegotiated.length})</summary>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Vencimento</th>
                  <th>Compra</th>
                  <th>Parcela</th>
                  <th>Valor</th>
                  <th>Pago no caixa antes</th>
                </tr>
              </thead>
              <tbody>
                {renegotiated.map((item) => (
                  <tr key={item.id}>
                    <td>{dayText(item.due_date)}</td>
                    <td>
                      {(item.source ?? (item.legacy ? "legacy" : "sale")) === "sale" ? (
                        <a href={`/vendas/${item.sale_id}`}>{item.sale_code}</a>
                      ) : (
                        <span title={item.operation_reason ?? "Venda do sistema anterior"}>{item.sale_code}</span>
                      )}
                    </td>
                    <td>
                      {item.number} de {item.count}
                    </td>
                    <td>{brl(item.amount)}</td>
                    <td>{brl(item.paid_principal)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}

      {(credit.dependents ?? []).length > 0 && (
        <>
          <h3>Dependentes no crediário</h3>
          {credit.dependents!.map((dependent) => (
            <DependentToggle key={dependent.id} customerId={customerId} dependent={dependent} canManage={canManage} />
          ))}
        </>
      )}

      <details className={styles.reason}>
        <summary>Histórico da conta</summary>
        <ul>
          {(credit.events ?? []).map((event, index) => (
            <li key={index}>
              {dateTimeText(event.created_at)} · {event.changed_by_name}: {eventText(event)}
              {event.reason && <small className={styles.hint}> · {event.reason}</small>}
            </li>
          ))}
        </ul>
      </details>
    </section>
  );
}
