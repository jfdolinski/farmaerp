import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { dayText, money, periodOf } from "./shared";

export const metadata: Metadata = { title: "Comissões · Suri" };

interface Summary {
  view_all: boolean;
  sellers: { seller_id: string; code: number | null; name: string; sold: number; returned: number; commission: number; sales: number }[];
  total: { sold: number; returned: number; commission: number };
}

type SearchParams = Promise<{ de?: string; ate?: string; filial?: string }>;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;

export default function CommissionsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando comissões...</p>}>
        <CommissionsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function CommissionsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/comissoes");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando comissões...</p>}>
      <CommissionsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function CommissionsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const params = await searchParams;
  const { from, to } = periodOf(params);
  const branch = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const query = new URLSearchParams({ from, to, ...(branch ? { branch } : {}) });
  const [result, branches] = await Promise.all([
    apiFetch<Summary>(`/admin/commissions?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/comissoes");
  const detail = new URLSearchParams({ de: from, ate: to, ...(branch ? { filial: branch } : {}) }).toString();

  return (
    <>
      <h1>Comissões</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Comissão de cada vendedor sobre o valor pago dos itens que ele atendeu, pelo percentual do tipo Comissão que
          valia na hora da venda
          {can(user, "rules.view") || can(user, "rules.manage") ? (
            <>
              {" "}
              (em <Link href="/regras">Regras</Link>)
            </>
          ) : null}
          . Devoluções e vendas canceladas são descontadas.
          {result.ok && !result.data.view_all && " Você vê só a sua comissão."}
        </p>
        <form action="/comissoes" className={styles.inline}>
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
          <button type="submit">Filtrar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && result.data.sellers.length === 0 && (
          <p className={styles.hint}>
            Nenhuma comissão de {dayText(from)} a {dayText(to)}. Só geram comissão as vendas com vendedor e de produtos com
            regra de comissão.
          </p>
        )}
        {result.ok && result.data.sellers.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Vendedor</th>
                  <th>Vendas</th>
                  <th>Vendido</th>
                  <th>Devolvido ou cancelado</th>
                  <th>Comissão</th>
                </tr>
              </thead>
              <tbody>
                {result.data.sellers.map((row) => (
                  <tr key={row.seller_id}>
                    <td>
                      <Link href={`/comissoes/${row.seller_id}?${detail}`}>
                        {row.code !== null ? `${row.code} · ` : ""}
                        {row.name}
                      </Link>
                    </td>
                    <td>{row.sales.toLocaleString("pt-BR")}</td>
                    <td>{money(row.sold)}</td>
                    <td>{money(row.returned)}</td>
                    <td>
                      <strong>{money(row.commission)}</strong>
                    </td>
                  </tr>
                ))}
              </tbody>
              {result.data.sellers.length > 1 && (
                <tfoot>
                  <tr>
                    <td>Total</td>
                    <td />
                    <td>{money(result.data.total.sold)}</td>
                    <td>{money(result.data.total.returned)}</td>
                    <td>
                      <strong>{money(result.data.total.commission)}</strong>
                    </td>
                  </tr>
                </tfoot>
              )}
            </table>
          </div>
        )}
      </section>
    </>
  );
}
