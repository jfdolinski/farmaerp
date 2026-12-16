import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { adjustmentsText, brl, dateText, PayableRow, STATUS_LABELS } from "./format";
import { AdjustForm, AdjustmentList, PayForm, PaymentList } from "./ui";

export const metadata: Metadata = { title: "Contas a pagar · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const STATUS_FILTERS = [
  ["open", "Em aberto"],
  ["overdue", "Vencidos"],
  ["paid", "Pagos"],
  ["all", "Todos"],
] as const;

export default function PayablesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as contas a pagar...</p>}>
        <PayablesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function PayablesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/contas-a-pagar");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as contas a pagar...</p>}>
      <PayablesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function PayablesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "purchases.view") && !can(user, "payables.pay") && !can(user, "expenses.view") && !can(user, "expenses.manage")) {
    return (
      <>
        <h1>Contas a pagar</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as contas a pagar.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const param = (key: string) => (typeof raw[key] === "string" ? (raw[key] as string) : "");
  const status = STATUS_FILTERS.some(([id]) => id === param("situacao")) ? param("situacao") : "open";
  const query = new URLSearchParams({ status });
  if (param("filial")) query.set("branch", param("filial"));
  if (param("de")) query.set("from", param("de"));
  if (param("ate")) query.set("to", param("ate"));
  if (param("fornecedor")) query.set("supplier", param("fornecedor"));
  const [result, branches] = await Promise.all([
    apiFetch<{ today: string; rows: PayableRow[] }>(`/admin/payables?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/contas-a-pagar");
  const rows = result.ok ? result.data.rows : [];
  const today = result.ok ? result.data.today : "";
  const total = rows.reduce((sum, row) => sum + row.balance, 0);
  const overdue = rows.filter((row) => row.overdue).reduce((sum, row) => sum + row.balance, 0);
  const link = (changes: Record<string, string>) => {
    const next = new URLSearchParams({ situacao: status, filial: param("filial"), de: param("de"), ate: param("ate"), fornecedor: param("fornecedor"), ...changes });
    for (const [key, value] of [...next.entries()]) if (!value) next.delete(key);
    return `/contas-a-pagar?${next.toString()}`;
  };

  return (
    <>
      <h1>Contas a pagar</h1>
      <p className={styles.hint}>
        Títulos das notas de entrada lançadas e das despesas. A baixa registra o pagamento (parcial ou total); o estorno devolve o saldo e
        fica registrado com o motivo. Desconto, acréscimo e taxa de boleto do título mudam o valor a pagar e podem ser ajustados enquanto
        o título não tem baixa.
      </p>
      <nav className={styles.inline} aria-label="Situação">
        {STATUS_FILTERS.map(([id, label]) => (
          <Link key={id} href={link({ situacao: id })} aria-current={id === status ? "page" : undefined} className={id === status ? styles.active : undefined}>
            {label}
          </Link>
        ))}
      </nav>
      <form className={styles.inline} action="/contas-a-pagar">
        <input type="hidden" name="situacao" value={status} />
        {param("fornecedor") && <input type="hidden" name="fornecedor" value={param("fornecedor")} />}
        <label>
          Filial
          <select name="filial" defaultValue={param("filial")}>
            <option value="">Todas</option>
            {branches.ok &&
              branches.data.map((branch) => (
                <option key={branch.id} value={branch.id}>
                  {branch.name}
                </option>
              ))}
          </select>
        </label>
        <label>
          Vencimento de
          <input type="date" name="de" defaultValue={param("de")} />
        </label>
        <label>
          até
          <input type="date" name="ate" defaultValue={param("ate")} />
        </label>
        <button type="submit">Filtrar</button>
      </form>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && (
        <section className={styles.card}>
          <p>
            {rows.length} {rows.length === 1 ? "título" : "títulos"} · saldo {brl(total)}
            {overdue > 0 && <span className={styles.warning}> · vencido {brl(overdue)}</span>}
            {rows.length === 500 && <span className={styles.hint}> (mostrando os 500 primeiros: filtre para ver o resto)</span>}
          </p>
          {rows.length === 0 && <p className={styles.hint}>Nenhum título nesta situação.</p>}
          {rows.length > 0 && (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Vencimento</th>
                    <th>Fornecedor</th>
                    <th>Origem</th>
                    <th>Valor</th>
                    <th>A pagar</th>
                    <th>Saldo</th>
                    <th>Situação</th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((row) => (
                    <tr key={row.id}>
                      <td>
                        {dateText(row.due_date)}
                        {row.overdue && <small className={styles.warning}> vencido</small>}
                      </td>
                      <td>
                        {row.supplier_name}
                        <small className={styles.hint}> {row.branch_name}</small>
                      </td>
                      <td>
                        {row.expense_id ? (
                          <Link href={`/despesas?mes=${(row.expense_competence ?? "").slice(0, 7)}`}>
                            Despesa: {row.expense_type}
                            {row.expense_description && ` (${row.expense_description})`}
                          </Link>
                        ) : (
                          <Link href={`/notas/${row.invoice_id}?aba=pagar`}>
                            {row.invoice_number}/{row.invoice_series}
                          </Link>
                        )}
                        <small className={styles.hint}> título {row.number ?? row.line}</small>
                        {row.expense_amount_pending && <small className={styles.warning}> valor a confirmar</small>}
                      </td>
                      <td>{brl(row.amount)}</td>
                      <td>
                        {brl(row.amount_due)}
                        {adjustmentsText(row) && <small className={styles.hint}> {adjustmentsText(row)}</small>}
                      </td>
                      <td>{brl(row.balance)}</td>
                      <td>
                        <span className={`${styles.badge} ${row.status === "paid" ? styles.active : row.overdue ? styles.revoked : styles.pending}`}>
                          {STATUS_LABELS[row.status]}
                        </span>
                        {row.paid_at && <small className={styles.hint}> em {dateText(row.paid_at)}</small>}
                        <details>
                          <summary>{row.payments.length > 0 ? `Baixas (${row.payments.length})` : row.can_pay && row.status !== "paid" ? "Dar baixa" : "Baixas"}</summary>
                          <PaymentList row={row} />
                          {row.can_pay && row.status !== "paid" && <PayForm row={row} today={today} />}
                        </details>
                        {(row.can_adjust || row.adjustments.length > 0) && (
                          <details>
                            <summary>{row.can_adjust ? "Ajustar" : `Ajustes (${row.adjustments.length})`}</summary>
                            <AdjustmentList row={row} />
                            {row.can_adjust && <AdjustForm row={row} />}
                          </details>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      )}
    </>
  );
}
