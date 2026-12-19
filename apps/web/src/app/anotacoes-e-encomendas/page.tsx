import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import type { RequestList } from "./logic";
import { RequestTable } from "./list";
import { NewRequest } from "./ui";
import styles from "../terminais/page.module.css";
import calc from "../produtos/curva-abc/calculadora/calculator.module.css";

export const metadata: Metadata = { title: "Anotações e encomendas · Suri" };

type Search = Promise<{ filial?: string; tipo?: string; situacao?: string }>;
const PATH = "/anotacoes-e-encomendas";
const KINDS: [string, string][] = [["", "Anotações e encomendas"], ["note", "Só anotações"], ["customer_order", "Só encomendas"]];
const STATUSES: [string, string][] = [
  ["pending", "Em aberto"],
  ["", "Todas"],
  ["open", "Aguardando compra"],
  ["ordered", "Pedido feito"],
  ["arrived", "Chegou"],
  ["delivered", "Entregue ao cliente"],
  ["dismissed", "Dispensada"],
];

export default function PurchaseRequestsPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as anotações e encomendas...</p>}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as anotações e encomendas...</p>}>
      <Data searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function Data({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Anotações e encomendas</h1>
    </div>
  );
  if (!can(user, "purchases.request") && !can(user, "purchases.order") && !can(user, "purchases.suggest")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver as anotações de compra e as encomendas.</p>
        </section>
      </>
    );
  }
  const { filial, tipo, situacao } = await searchParams;
  const branches = await apiFetch<{ id: string; name: string }[]>("/admin/branches");
  if (!branches.ok) redirectIfNeeded(branches.error, PATH);
  const branchList = branches.ok ? branches.data : [];
  const selected = branchList.find((row) => row.id === filial) ?? branchList[0];
  const kind = KINDS.some(([value]) => value === tipo) ? (tipo ?? "") : "";
  const status = situacao === undefined ? "pending" : STATUSES.some(([value]) => value === situacao) ? situacao : "pending";
  const params = new URLSearchParams();
  if (selected) params.set("branch", selected.id);
  if (kind) params.set("kind", kind);
  if (status) params.set("status", status);
  const list = selected ? await apiFetch<RequestList>(`/admin/purchase-requests?${params.toString()}`) : null;
  if (list && !list.ok) redirectIfNeeded(list.error, PATH);

  return (
    <>
      {header}
      <p className={styles.hint}>
        O que a loja pede ao comprador. A anotação destaca o produto na{" "}
        <Link href={selected ? `/sugestao-de-compra?filial=${selected.id}` : "/sugestao-de-compra"}>sugestão de compra</Link>; a encomenda
        de cliente também soma na quantidade a comprar. A situação muda sozinha quando o pedido de compra é enviado e quando a nota
        chega.
      </p>
      {!branches.ok && <ErrorNotice error={branches.error} />}
      {list && !list.ok && <ErrorNotice error={list.error} />}
      {selected && list?.ok && (
        <>
          <section className={styles.card}>
            <div className={calc.facts}>
              <div className={calc.fact}>
                <strong>{list.data.waiting}</strong>
                <span>aguardando compra</span>
              </div>
              <div className={calc.fact}>
                <strong>{list.data.ordered}</strong>
                <span>com pedido feito</span>
              </div>
              <div className={calc.fact}>
                <strong>{list.data.toDeliver}</strong>
                <span>{list.data.toDeliver === 1 ? "encomenda chegou: avisar o cliente" : "encomendas chegaram: avisar o cliente"}</span>
              </div>
            </div>
          </section>
          {list.data.canRequest && (
            <NewRequest branchId={selected.id} branchName={selected.name} />
          )}
        </>
      )}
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
            Tipo
            <select name="tipo" defaultValue={kind}>
              {KINDS.map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={status}>
              {STATUSES.map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {selected && list?.ok && (
        <section className={styles.card}>
          <h2>
            {list.data.total} {list.data.total === 1 ? "lançamento" : "lançamentos"} em {selected.name}
          </h2>
          <RequestTable rows={list.data.requests} userId={user.userId} resetKey={params.toString()} />
          {list.data.total > list.data.requests.length && (
            <p className={styles.hint}>Mostrando os {list.data.requests.length} mais novos; use os filtros para ver os demais.</p>
          )}
        </section>
      )}
    </>
  );
}
