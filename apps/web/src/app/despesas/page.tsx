import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { brl, dateText } from "../contas-a-pagar/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type ExpenseList, type ExpenseMailList, type ExpenseOptions, mailNote, monthText, shiftMonth, STATUS_LABELS, TAX_LABELS } from "./format";
import { MailFiles } from "./mail-files";
import { CancelExpenseForm, ConfirmAmountForm, ExpenseForm, TaxesForm } from "./ui";

export const metadata: Metadata = { title: "Despesas · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const STATUS_FILTERS = [
  ["active", "Todas"],
  ["open", "Em aberto"],
  ["paid", "Pagas"],
  ["cancelled", "Canceladas"],
] as const;

export default function ExpensesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as despesas...</p>}>
        <ExpensesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ExpensesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/despesas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as despesas...</p>}>
      <ExpensesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ExpensesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "expenses.view") && !can(user, "expenses.manage")) {
    return (
      <>
        <h1>Despesas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as despesas.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const param = (key: string) => (typeof raw[key] === "string" ? (raw[key] as string) : "");
  const status = STATUS_FILTERS.some(([id]) => id === param("situacao")) ? param("situacao") : "active";
  const query = new URLSearchParams({ status });
  if (/^\d{4}-(0[1-9]|1[0-2])$/.test(param("mes"))) query.set("month", param("mes"));
  if (param("filial")) query.set("branch", param("filial"));
  if (param("tipo")) query.set("type", param("tipo"));
  if (param("fornecedor")) query.set("supplier", param("fornecedor"));
  const [result, options, mails] = await Promise.all([
    apiFetch<ExpenseList>(`/admin/expenses?${query.toString()}`),
    apiFetch<ExpenseOptions>("/admin/expenses/options"),
    apiFetch<ExpenseMailList>("/admin/expenses/mails"),
  ]);
  const pendingMails = mails.ok ? mails.data.pending : 0;
  if (!result.ok) redirectIfNeeded(result.error, "/despesas");
  const data = result.ok ? result.data : null;
  const month = data?.month ?? (query.get("month") || "");
  const link = (changes: Record<string, string>) => {
    const next = new URLSearchParams({
      mes: month, situacao: status, filial: param("filial"), tipo: param("tipo"), fornecedor: param("fornecedor"), ...changes,
    });
    for (const [key, value] of [...next.entries()]) if (!value) next.delete(key);
    return `/despesas?${next.toString()}`;
  };
  const canLaunch = options.ok && options.data.branches.some((branch) => branch.can_manage);

  return (
    <>
      <h1>Despesas</h1>
      <p className={styles.hint}>
        Despesas por mês de competência. Cada parcela vira um título no <Link href="/contas-a-pagar">contas a pagar</Link>, onde é dada a
        baixa. Com rateio, o custo é dividido entre as filiais; o título fica na filial que paga.
        {options.ok && options.data.can_configure && (
          <>
            {" "}
            As contas que se repetem todo mês são geradas pelas <Link href="/despesas-programadas">despesas programadas</Link>.
          </>
        )}
      </p>
      {pendingMails > 0 && (
        <p className={styles.warning}>
          {pendingMails === 1 ? "1 fatura chegou" : `${pendingMails} faturas chegaram`} por e-mail e {pendingMails === 1 ? "precisa" : "precisam"} de
          conferência: <Link href="/faturas-por-email">ver as faturas por e-mail</Link>.
        </p>
      )}
      {month && (
        <nav className={styles.inline} aria-label="Mês de competência">
          <Link href={link({ mes: shiftMonth(month, -1) })}>← {monthText(shiftMonth(month, -1))}</Link>
          <strong>{monthText(month)}</strong>
          <Link href={link({ mes: shiftMonth(month, 1) })}>{monthText(shiftMonth(month, 1))} →</Link>
        </nav>
      )}
      <nav className={styles.inline} aria-label="Situação">
        {STATUS_FILTERS.map(([id, label]) => (
          <Link key={id} href={link({ situacao: id })} aria-current={id === status ? "page" : undefined} className={id === status ? styles.active : undefined}>
            {label}
          </Link>
        ))}
      </nav>
      <form className={styles.inline} action="/despesas">
        <input type="hidden" name="situacao" value={status} />
        <label>
          Mês
          <input type="month" name="mes" defaultValue={month} />
        </label>
        {options.ok && (
          <>
            <label>
              Filial
              <select name="filial" defaultValue={param("filial")}>
                <option value="">Todas</option>
                {options.data.branches
                  .filter((branch) => branch.can_view)
                  .map((branch) => (
                    <option key={branch.id} value={branch.id}>
                      {branch.name}
                    </option>
                  ))}
              </select>
            </label>
            <label>
              Tipo
              <select name="tipo" defaultValue={param("tipo")}>
                <option value="">Todos</option>
                {options.data.types.map((type) => (
                  <option key={type.id} value={type.id}>
                    {type.name}
                  </option>
                ))}
              </select>
            </label>
            <label>
              Fornecedor
              <select name="fornecedor" defaultValue={param("fornecedor")}>
                <option value="">Todos</option>
                {options.data.suppliers.map((supplier) => (
                  <option key={supplier.id} value={supplier.id}>
                    {supplier.name}
                  </option>
                ))}
              </select>
            </label>
          </>
        )}
        <button type="submit">Filtrar</button>
      </form>
      {!result.ok && <ErrorNotice error={result.error} />}

      {canLaunch && (
        <section className={styles.card}>
          <details>
            <summary>Lançar despesa</summary>
            <ExpenseForm options={options.data} month={month || options.data.today.slice(0, 7)} />
          </details>
        </section>
      )}

      {data && (
        <>
          <section className={styles.card}>
            <h2>Resumo de {monthText(data.month)}</h2>
            <p>
              Total: <strong>{brl(data.total)}</strong>
              <span className={styles.hint}> (com o rateio, sem as canceladas)</span>
            </p>
            {data.total > 0 && (
              <div className={styles.grid}>
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Tipo</th>
                        <th>Valor</th>
                        <th>%</th>
                      </tr>
                    </thead>
                    <tbody>
                      {data.by_type.map((item) => (
                        <tr key={item.type_id}>
                          <td>{item.name}</td>
                          <td>{brl(item.amount)}</td>
                          <td>{((item.amount * 100) / data.total).toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Filial</th>
                        <th>Valor</th>
                        <th>%</th>
                      </tr>
                    </thead>
                    <tbody>
                      {data.by_branch.map((item) => (
                        <tr key={item.branch_id}>
                          <td>{item.name}</td>
                          <td>{brl(item.amount)}</td>
                          <td>{((item.amount * 100) / data.total).toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%</td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              </div>
            )}
          </section>

          <section className={styles.card}>
            <p>
              {data.rows.length} {data.rows.length === 1 ? "despesa" : "despesas"}
              {data.rows.length === 500 && <span className={styles.hint}> (mostrando as 500 primeiras: filtre para ver o resto)</span>}
            </p>
            {data.rows.length === 0 && <p className={styles.hint}>Nenhuma despesa neste mês com estes filtros.</p>}
            {data.rows.length > 0 && (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Tipo</th>
                      <th>Fornecedor</th>
                      <th>Valor</th>
                      <th>Saldo</th>
                      <th>Próximo vencimento</th>
                      <th>Situação</th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.rows.map((row) => (
                      <tr key={row.id}>
                        <td>
                          {row.type_name}
                          {row.description && <small className={styles.hint}> {row.description}</small>}
                        </td>
                        <td>
                          {row.supplier_name}
                          <small className={styles.hint}>
                            {" "}
                            {row.branch_name}
                            {row.document_number && ` · doc. ${row.document_number}`}
                          </small>
                        </td>
                        <td>{brl(row.amount)}</td>
                        <td>{brl(row.balance)}</td>
                        <td>
                          {row.next_due && row.status !== "cancelled" ? dateText(row.next_due) : "—"}
                          {row.overdue && <small className={styles.warning}> vencida</small>}
                        </td>
                        <td>
                          <span
                            className={`${styles.badge} ${row.status === "paid" ? styles.active : row.status === "cancelled" || row.overdue ? styles.revoked : styles.pending}`}
                          >
                            {STATUS_LABELS[row.status]}
                          </span>
                          {row.amount_pending && <small className={styles.warning}> valor a confirmar</small>}
                          {row.mails.some((mail) => !mail.resolved) && <small className={styles.warning}> fatura por e-mail a conferir</small>}
                          <details>
                            <summary>Detalhes</summary>
                            <ul className={styles.bullets}>
                              {row.titles.map((title) => (
                                <li key={title.id}>
                                  Parcela {title.line}: {brl(title.amount)} para {dateText(title.due_date)}
                                  {title.amount_due !== title.amount &&
                                    ` (a pagar ${brl(title.amount_due)}: ${[
                                      title.discount > 0 && `desconto ${brl(title.discount)}`,
                                      title.surcharge > 0 && `acréscimo ${brl(title.surcharge)}`,
                                      title.bank_fee > 0 && `taxa de boleto ${brl(title.bank_fee)}`,
                                    ]
                                      .filter(Boolean)
                                      .join(", ")})`}
                                  {row.status !== "cancelled" &&
                                    (title.status === "paid"
                                      ? ` — paga${title.paid_at ? ` em ${dateText(title.paid_at)}` : ""}`
                                      : title.paid > 0
                                        ? ` — pago ${brl(title.paid)}`
                                        : title.overdue
                                          ? " — vencida"
                                          : " — em aberto")}
                                </li>
                              ))}
                            </ul>
                            {row.allocations.length > 1 && (
                              <p className={styles.hint}>
                                Rateio:{" "}
                                {row.allocations
                                  .map((item) => `${item.branch_name} ${item.percent.toLocaleString("pt-BR")}% (${brl(item.amount)})`)
                                  .join(", ")}
                              </p>
                            )}
                            {row.taxes.length > 0 && (
                              <p className={styles.hint}>
                                Impostos:{" "}
                                {row.taxes.map((tax) => `${TAX_LABELS[tax.kind]} ${brl(tax.amount)}${tax.creditable ? " (crédito)" : ""}`).join(", ")}
                              </p>
                            )}
                            {row.mails.map((mail) => (
                              <p key={mail.id} className={mail.resolved ? styles.hint : styles.warning}>
                                Fatura por e-mail em {dateText(mail.received_at.slice(0, 10))}: {mailNote(mail)} <MailFiles files={mail.files} />
                              </p>
                            ))}
                            <p className={styles.hint}>
                              {row.scheduled ? "Gerada pela programação em" : "Lançada em"} {dateText(row.created_at.slice(0, 10))}
                              {row.created_by_name && ` por ${row.created_by_name}`}.
                              {row.amount_pending && " O valor é uma estimativa: confirme quando a fatura chegar."}
                            </p>
                            {row.status === "cancelled" && (
                              <p className={styles.warning}>
                                Cancelada{row.cancelled_by_name && ` por ${row.cancelled_by_name}`}: {row.cancel_reason}
                              </p>
                            )}
                            {row.status !== "cancelled" && row.balance > 0 && (
                              <p>
                                <Link href={`/contas-a-pagar?fornecedor=${row.supplier_id}&situacao=all`}>Dar baixa no contas a pagar</Link>
                              </p>
                            )}
                            {row.can_manage && row.status !== "cancelled" && (
                              <details>
                                <summary>{row.taxes.length > 0 ? "Corrigir impostos" : "Informar impostos"}</summary>
                                <TaxesForm row={row} />
                              </details>
                            )}
                            {row.can_manage && row.can_adjust && <ConfirmAmountForm row={row} />}
                            {row.can_manage && row.status === "open" && <CancelExpenseForm row={row} />}
                            {row.can_manage && (row.status === "partial" || row.status === "paid") && (
                              <p className={styles.hint}>Para cancelar, estorne antes as baixas no contas a pagar.</p>
                            )}
                          </details>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        </>
      )}
    </>
  );
}
