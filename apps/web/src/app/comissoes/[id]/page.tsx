import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { dayText, money, percent, periodOf } from "../shared";

export const metadata: Metadata = { title: "Extrato de comissões · Suri" };

interface Statement {
  seller: { id: string; code: number | null; name: string };
  total: { sold: number; returned: number; commission: number; entries: number };
  truncated: boolean;
  entries: {
    id: string;
    kind: "sale" | "return" | "cancel";
    occurred_at: string;
    sale_id: string;
    sale_code: string;
    branch_name: string;
    product_code: number;
    product_name: string;
    base_amount: number;
    rate: number;
    amount: number;
    rule_level: string | null;
    rule_target: string | null;
  }[];
}

const KINDS: Record<Statement["entries"][number]["kind"], string> = {
  sale: "Venda",
  return: "Devolução",
  cancel: "Venda cancelada",
};
const LEVELS: Record<string, string> = {
  product: "Produto",
  price_family: "Família de preço",
  manufacturer: "Fabricante",
  subcategory: "Subcategoria",
  category: "Categoria",
  department: "Departamento",
  pricing_group: "Grupo de precificação",
  commission_group: "Grupo de comissão",
  store_default: "Padrão da loja",
};

type Params = Promise<{ id: string }>;
type SearchParams = Promise<{ de?: string; ate?: string; filial?: string }>;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const dateTimeText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

export default function CommissionStatementPage({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando extrato...</p>}>
        <StatementContent params={params} searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function StatementContent({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  const { id } = await params;
  const user = await requireUser(`/comissoes/${id}`);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando extrato...</p>}>
      <StatementData params={params} searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function StatementData({ params, searchParams, user }: { params: Params; searchParams: SearchParams; user: CurrentUser }) {
  const { id } = await params;
  const query = await searchParams;
  const { from, to } = periodOf(query);
  const branch = typeof query.filial === "string" && UUID.test(query.filial) ? query.filial : "";
  const back = `/comissoes?${new URLSearchParams({ de: from, ate: to, ...(branch ? { filial: branch } : {}) }).toString()}`;
  const result = await apiFetch<Statement>(
    `/admin/commissions/${encodeURIComponent(id)}?${new URLSearchParams({ from, to, ...(branch ? { branch } : {}) }).toString()}`,
  );
  if (!result.ok) redirectIfNeeded(result.error, `/comissoes/${id}`);
  if (!result.ok) {
    return (
      <>
        <h1>Extrato de comissões</h1>
        <ErrorNotice error={result.error} />
        <p>
          <Link href={back}>Voltar às comissões</Link>
        </p>
      </>
    );
  }
  const { seller, total, entries, truncated } = result.data;
  const seesSales = can(user, "sales.view");

  return (
    <>
      <h1>
        Comissões de {seller.code !== null ? `${seller.code} · ` : ""}
        {seller.name}
      </h1>
      <section className={styles.card}>
        <p>
          <Link href={back}>Voltar às comissões</Link>
        </p>
        <p>
          De {dayText(from)} a {dayText(to)}: vendido {money(total.sold)}, devolvido ou cancelado {money(total.returned)},
          comissão <strong>{money(total.commission)}</strong>.
        </p>
        <form action={`/comissoes/${seller.id}`} className={styles.inline}>
          {branch && <input type="hidden" name="filial" value={branch} />}
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {entries.length === 0 && <p className={styles.hint}>Nenhuma comissão no período.</p>}
        {entries.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Quando</th>
                  <th>O quê</th>
                  <th>Venda</th>
                  <th>Produto</th>
                  <th>Valor pago</th>
                  <th>Percentual</th>
                  <th>Comissão</th>
                </tr>
              </thead>
              <tbody>
                {entries.map((row) => (
                  <tr key={row.id}>
                    <td>{dateTimeText(row.occurred_at)}</td>
                    <td>{KINDS[row.kind]}</td>
                    <td>
                      {seesSales ? <Link href={`/vendas/${row.sale_id}`}>{row.sale_code}</Link> : row.sale_code}
                      <small className={styles.hint}> · {row.branch_name}</small>
                    </td>
                    <td>
                      {row.product_code} · {row.product_name}
                    </td>
                    <td>{money(row.base_amount)}</td>
                    <td>
                      {percent(row.rate)}
                      {row.rule_level && (
                        <small className={styles.hint}>
                          {" "}
                          · {LEVELS[row.rule_level] ?? row.rule_level}
                          {row.rule_target ? `: ${row.rule_target}` : ""}
                        </small>
                      )}
                    </td>
                    <td>
                      <strong>{money(row.amount)}</strong>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {truncated && (
          <p className={styles.warning}>
            O extrato mostra as 2.000 linhas mais recentes; o total acima é do período inteiro. Diminua o período para ver
            todas.
          </p>
        )}
      </section>
    </>
  );
}
