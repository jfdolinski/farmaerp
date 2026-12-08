import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { brl } from "../contas-a-pagar/format";
import { type ExpenseOptions, monthText, TAX_KINDS, TAX_LABELS, type TaxKind } from "../despesas/format";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Créditos tributários · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

interface TaxCredits {
  from: string;
  to: string;
  totals: { kind: TaxKind; credit: number; other: number }[];
  months: { month: string; branch_id: string; branch_name: string; kind: TaxKind; credit: number; other: number }[];
  rows: {
    id: string;
    expense_id: string;
    month: string;
    branch_name: string;
    type_name: string;
    supplier_name: string;
    description: string | null;
    document_number: string | null;
    expense_amount: number;
    kind: TaxKind;
    base: number | null;
    rate: number | null;
    amount: number;
    creditable: boolean;
    source: "manual" | "xml";
  }[];
}

const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;

export default function TaxCreditsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os créditos tributários...</p>}>
        <TaxCreditsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function TaxCreditsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/creditos-tributarios");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os créditos tributários...</p>}>
      <TaxCreditsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function TaxCreditsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "expenses.view") && !can(user, "expenses.manage")) {
    return (
      <>
        <h1>Créditos tributários</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os créditos tributários.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const param = (key: string) => (typeof raw[key] === "string" ? (raw[key] as string) : "");
  const query = new URLSearchParams();
  if (MONTH.test(param("de"))) query.set("from", param("de"));
  if (MONTH.test(param("ate"))) query.set("to", param("ate"));
  if (param("filial")) query.set("branch", param("filial"));
  const [result, options] = await Promise.all([
    apiFetch<TaxCredits>(`/admin/expenses/tax-credits?${query.toString()}`),
    apiFetch<ExpenseOptions>("/admin/expenses/options"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/creditos-tributarios");
  const data = result.ok ? result.data : null;
  const totals = data ? TAX_KINDS.flatMap((kind) => data.totals.filter((item) => item.kind === kind)) : [];
  const creditTotal = totals.reduce((sum, item) => sum + item.credit, 0);
  // Um quadro por mês e filial, com os impostos na ordem da tela.
  const groups = new Map<string, { month: string; branch: string; cells: TaxCredits["months"] }>();
  for (const cell of data?.months ?? []) {
    const key = `${cell.month}|${cell.branch_id}`;
    const group = groups.get(key) ?? { month: cell.month, branch: cell.branch_name, cells: [] };
    group.cells.push(cell);
    groups.set(key, group);
  }

  return (
    <>
      <h1>Créditos tributários</h1>
      <p className={styles.hint}>
        Impostos informados nas <Link href="/despesas">despesas</Link> não canceladas, por mês de competência. O crédito é da filial que
        paga a despesa. As retenções aparecem à parte: não geram crédito.
      </p>
      <form className={styles.inline} action="/creditos-tributarios">
        <label>
          De
          <input type="month" name="de" defaultValue={data?.from ?? param("de")} />
        </label>
        <label>
          até
          <input type="month" name="ate" defaultValue={data?.to ?? param("ate")} />
        </label>
        {options.ok && (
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
        )}
        <button type="submit">Filtrar</button>
      </form>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && (
        <>
          <section className={styles.card}>
            <h2>
              Total de {monthText(data.from)} a {monthText(data.to)}
            </h2>
            <p>
              Crédito no período: <strong>{brl(creditTotal)}</strong>
            </p>
            {totals.length === 0 && <p className={styles.hint}>Nenhum imposto informado nas despesas deste período.</p>}
            {totals.length > 0 && (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Imposto</th>
                      <th>Gera crédito</th>
                      <th>Sem crédito</th>
                    </tr>
                  </thead>
                  <tbody>
                    {totals.map((item) => (
                      <tr key={item.kind}>
                        <td>{TAX_LABELS[item.kind]}</td>
                        <td>{brl(item.credit)}</td>
                        <td>{brl(item.other)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>

          {groups.size > 0 && (
            <section className={styles.card}>
              <h2>Por mês e filial</h2>
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Mês</th>
                      <th>Filial</th>
                      <th>Crédito</th>
                      <th>Sem crédito</th>
                    </tr>
                  </thead>
                  <tbody>
                    {[...groups.values()].map((group) => (
                      <tr key={`${group.month}|${group.branch}`}>
                        <td>{monthText(group.month)}</td>
                        <td>{group.branch}</td>
                        <td>
                          {group.cells.filter((cell) => cell.credit > 0).map((cell) => `${TAX_LABELS[cell.kind]} ${brl(cell.credit)}`).join(", ") || "—"}
                        </td>
                        <td>
                          {group.cells.filter((cell) => cell.other > 0).map((cell) => `${TAX_LABELS[cell.kind]} ${brl(cell.other)}`).join(", ") || "—"}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </section>
          )}

          {data.rows.length > 0 && (
            <section className={styles.card}>
              <h2>Despesas de origem</h2>
              {data.rows.length === 1000 && <p className={styles.hint}>Mostrando os 1.000 primeiros: diminua o período para ver o resto.</p>}
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Mês</th>
                      <th>Despesa</th>
                      <th>Imposto</th>
                      <th>Base</th>
                      <th>Alíquota</th>
                      <th>Valor</th>
                      <th>Crédito</th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.rows.map((row) => (
                      <tr key={row.id}>
                        <td>
                          <Link href={`/despesas?mes=${row.month}`}>{monthText(row.month)}</Link>
                        </td>
                        <td>
                          {row.type_name}: {row.supplier_name}
                          <small className={styles.hint}>
                            {" "}
                            {row.branch_name} · {brl(row.expense_amount)}
                            {row.document_number && ` · doc. ${row.document_number}`}
                          </small>
                        </td>
                        <td>
                          {TAX_LABELS[row.kind]}
                          {row.source === "xml" && <small className={styles.hint}> do XML</small>}
                        </td>
                        <td>{row.base === null ? "—" : brl(row.base)}</td>
                        <td>{row.rate === null ? "—" : `${row.rate.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`}</td>
                        <td>{brl(row.amount)}</td>
                        <td>{row.creditable ? "Sim" : "Não"}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            </section>
          )}
        </>
      )}
    </>
  );
}
