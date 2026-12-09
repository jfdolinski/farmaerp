import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { money, type OrderList, STATUS_LABEL } from "./logic";
import { NewOrder } from "./ui";
import styles from "../terminais/page.module.css";
import calc from "../produtos/curva-abc/calculadora/calculator.module.css";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Pedidos de compra · Suri" };

type Search = Promise<{ filial?: string; situacao?: string; fornecedor?: string }>;
const PATH = "/pedidos-de-compra";
const FILTERS: [string, string][] = [
  ["open", "Em aberto"],
  ["", "Todos"],
  ["draft", STATUS_LABEL.draft],
  ["sent", STATUS_LABEL.sent],
  ["partial", STATUS_LABEL.partial],
  ["received", STATUS_LABEL.received],
  ["closed", STATUS_LABEL.closed],
  ["cancelled", STATUS_LABEL.cancelled],
];
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

export default function PurchaseOrdersPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os pedidos de compra...</p>}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os pedidos de compra...</p>}>
      <Data searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function Data({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Pedidos de compra</h1>
    </div>
  );
  if (!can(user, "purchases.order") && !can(user, "purchases.suggest")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver os pedidos de compra.</p>
        </section>
      </>
    );
  }
  const { filial, situacao, fornecedor } = await searchParams;
  const branches = await apiFetch<{ id: string; name: string }[]>("/admin/branches");
  if (!branches.ok) redirectIfNeeded(branches.error, PATH);
  const branchList = branches.ok ? branches.data : [];
  const selected = branchList.find((row) => row.id === filial) ?? branchList[0];
  const status = situacao === undefined ? "open" : FILTERS.some(([value]) => value === situacao) ? situacao : "open";
  const supplier = fornecedor && /^[0-9a-f-]{36}$/i.test(fornecedor) ? fornecedor : "";
  const params = new URLSearchParams();
  if (selected) params.set("branch", selected.id);
  if (status) params.set("status", status);
  if (supplier) params.set("supplier", supplier);
  const list = selected ? await apiFetch<OrderList>(`/admin/purchase-orders?${params.toString()}`) : null;
  if (list && !list.ok) redirectIfNeeded(list.error, PATH);

  return (
    <>
      {header}
      <p className={styles.hint}>
        O pedido nasce da <Link href={selected ? `/sugestao-de-compra?filial=${selected.id}` : "/sugestao-de-compra"}>sugestão de compra</Link> ou
        à mão, aqui. Depois de enviado, o que falta chegar conta como mercadoria a caminho, e a nota de compra lançada dá baixa
        sozinha.
      </p>
      {!branches.ok && <ErrorNotice error={branches.error} />}
      {selected && (
        <form action={PATH} className={styles.inline}>
          {branchList.length > 1 && (
            <label>
              Filial
              <select name="filial" defaultValue={selected.id}>
                {branchList.map((row) => (
                  <option key={row.id} value={row.id}>
                    {row.name}
                  </option>
                ))}
              </select>
            </label>
          )}
          <label>
            Situação
            <select name="situacao" defaultValue={status}>
              {FILTERS.map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Fornecedor
            <select name="fornecedor" defaultValue={supplier}>
              <option value="">Todos</option>
              {list?.ok &&
                list.data.suppliers.map((row) => (
                  <option key={row.id} value={row.id}>
                    {row.name}
                  </option>
                ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {list && !list.ok && <ErrorNotice error={list.error} />}
      {selected && list?.ok && (
        <>
          {list.data.canManage && <NewEntry label="Novo pedido"><NewOrder branchId={selected.id} branchName={selected.name} /></NewEntry>}
          <section className={styles.card}>
            <h2>
              {list.data.total} {list.data.total === 1 ? "pedido" : "pedidos"} em {selected.name}
            </h2>
            {list.data.orders.length === 0 ? (
              <p>Nenhum pedido de compra com este filtro.</p>
            ) : (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Pedido</th>
                      <th>Fornecedor</th>
                      <th>Situação</th>
                      <th>Produtos</th>
                      <th>Falta chegar</th>
                      <th>Total estimado</th>
                      <th>Gravado em</th>
                      <th>Enviado em</th>
                    </tr>
                  </thead>
                  <tbody>
                    {list.data.orders.map((order) => (
                      <tr key={order.id}>
                        <td>
                          <Link href={`${PATH}/${order.id}`}>nº {order.number}</Link>
                        </td>
                        <td>{order.supplierName}</td>
                        <td>
                          <span className={calc.status}>{STATUS_LABEL[order.status]}</span>
                        </td>
                        <td className={calc.number}>{order.products}</td>
                        <td className={calc.number}>
                          {order.status === "sent" || order.status === "partial" ? `${order.pending} de ${order.products}` : "—"}
                        </td>
                        <td className={calc.number}>{money(order.total)}</td>
                        <td>{day(order.createdAt)}</td>
                        <td>{order.sentAt ? day(order.sentAt) : "—"}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            {list.data.total > list.data.orders.length && (
              <p className={styles.hint}>Mostrando os {list.data.orders.length} mais novos; filtre por situação ou fornecedor para ver os demais.</p>
            )}
          </section>
        </>
      )}
    </>
  );
}
