import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { brl, dateTimeText, FISCAL_LABELS, PAYMENT_LABELS, SITUATION_LABELS } from "./labels";

export const metadata: Metadata = { title: "Vendas · Suri" };

interface SaleRow {
  id: string;
  code: string;
  branch_name: string;
  terminal_name: string;
  sold_at: string;
  operator_name: string;
  customer_name: string | null;
  total: string;
  item_count: number;
  payment_methods: string[];
  fiscal_status: string;
  alert_count: number;
  /** normal, partially_returned, returned ou canceled. */
  situation: string;
}

type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; alertas?: string; situacao?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function SalesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando vendas...</p>}>
        <SalesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SalesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/vendas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando vendas...</p>}>
      <SalesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function SalesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Vendas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as vendas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const onlyAlerts = params.alertas === "1";
  const situation = typeof params.situacao === "string" && params.situacao in SITUATION_LABELS ? params.situacao : "";
  const query = new URLSearchParams({ from, to, ...(branch ? { branch } : {}), ...(situation ? { situacao: situation } : {}) });
  const [sales, branches] = await Promise.all([
    apiFetch<SaleRow[]>(`/admin/sales?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!sales.ok) redirectIfNeeded(sales.error, "/vendas");
  const rows = sales.ok ? sales.data.filter((row) => !onlyAlerts || row.alert_count > 0) : [];
  // A cancelada aparece na lista, mas não soma.
  const total = rows.filter((row) => row.situation !== "canceled").reduce((sum, row) => sum + Number(row.total), 0);
  const canceled = rows.filter((row) => row.situation === "canceled").length;

  return (
    <>
      <h1>Vendas</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Vendas que chegaram dos PDVs, pela hora em que aconteceram na loja. A nota fiscal fica pendente até a emissão
          pelo PDV. Os alertas mostram o que a central achou ao receber: a venda vale, mas merece uma olhada.
        </p>
        <form action="/vendas" className={styles.inline}>
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(branches.ok ? branches.data : []).map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={situation}>
              <option value="">Todas</option>
              {Object.entries(SITUATION_LABELS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            <input type="checkbox" name="alertas" value="1" defaultChecked={onlyAlerts} />
            Só com alerta
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!sales.ok && <ErrorNotice error={sales.error} />}
        {sales.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma venda no período.</p>}
        {rows.length > 0 && (
          <>
            <p>
              <strong>{rows.length.toLocaleString("pt-BR")}</strong> {rows.length === 1 ? "venda" : "vendas"} ·{" "}
              <strong>{brl(total)}</strong>
              {canceled > 0 && ` (${canceled === 1 ? "1 cancelada fora do total" : `${canceled} canceladas fora do total`})`}
            </p>
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Venda</th>
                    <th>Quando</th>
                    <th>Filial e terminal</th>
                    <th>Operador</th>
                    <th>Cliente</th>
                    <th>Pagamento</th>
                    <th>Total</th>
                    <th>Situação</th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((row) => (
                    <tr key={row.id}>
                      <td>
                        <Link href={`/vendas/${row.id}`}>{row.code}</Link>
                      </td>
                      <td>{dateTimeText(row.sold_at)}</td>
                      <td>
                        {row.branch_name}
                        <small className={styles.hint}> · {row.terminal_name}</small>
                      </td>
                      <td>{row.operator_name}</td>
                      <td>{row.customer_name ?? "Não identificado"}</td>
                      <td>{row.payment_methods.map((method) => PAYMENT_LABELS[method] ?? method).join(", ")}</td>
                      <td>{brl(row.total)}</td>
                      <td>
                        {row.situation !== "normal" && (
                          <small className={styles.warning}>{SITUATION_LABELS[row.situation] ?? row.situation}</small>
                        )}
                        <small>{FISCAL_LABELS[row.fiscal_status] ?? row.fiscal_status}</small>
                        {row.alert_count > 0 && (
                          <small className={styles.warning}>
                            {row.alert_count === 1 ? "1 alerta" : `${row.alert_count} alertas`}
                          </small>
                        )}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
        {sales.ok && sales.data.length >= 500 && (
          <p className={styles.warning}>A lista mostra as 500 vendas mais recentes do período. Diminua o período para ver todas.</p>
        )}
      </section>
    </>
  );
}
