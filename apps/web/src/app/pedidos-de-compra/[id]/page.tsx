import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { eventText, type Order, STATUS_LABEL } from "../logic";
import { OrderView } from "../ui";
import styles from "../../terminais/page.module.css";
import calc from "../../produtos/curva-abc/calculadora/calculator.module.css";
import print from "../../convenios/print.module.css";

export const metadata: Metadata = { title: "Pedido de compra · Suri" };

type Params = Promise<{ id: string }>;
const instant = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const number = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });

export default function PurchaseOrderPage({ params }: { params: Params }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o pedido de compra...</p>}>
        <Content params={params} />
      </Suspense>
    </main>
  );
}

async function Content({ params }: { params: Params }) {
  const { id } = await params;
  const path = `/pedidos-de-compra/${id}`;
  const user = await requireUser(path);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o pedido de compra...</p>}>
      <Data id={id} path={path} user={user} />
    </Shell>
  );
}

async function Data({ id, path, user }: { id: string; path: string; user: CurrentUser }) {
  const result = await apiFetch<Order>(`/admin/purchase-orders/${encodeURIComponent(id)}`);
  if (!result.ok) {
    redirectIfNeeded(result.error, path);
    return (
      <>
        <div className={styles.header}>
          <h1>Pedido de compra</h1>
        </div>
        <ErrorNotice error={result.error} />
        <p className={styles.hint}>
          <Link href="/pedidos-de-compra">Voltar para os pedidos de compra</Link>
        </p>
      </>
    );
  }
  const order = result.data;
  return (
    <>
      <div className={styles.header}>
        <h1>
          Pedido de compra nº {order.number} <span className={calc.status}>{STATUS_LABEL[order.status]}</span>
        </h1>
      </div>
      <p>
        <strong>{order.supplierName}</strong>, para {order.branchName}. Gravado em {day(order.createdAt)}
        {order.sentAt && `, enviado em ${day(order.sentAt)}`}.
      </p>
      <p className={`${styles.hint} ${print.noPrint}`}>
        <Link href={`/pedidos-de-compra?filial=${order.branchId}`}>Voltar para os pedidos de compra</Link>
      </p>

      <OrderView key={`${order.status}:${order.items.map((item) => `${item.productId}=${item.quantity}`).join(",")}`} order={order} canWhatsapp={can(user, "whatsapp.send")} />

      {order.invoices.length > 0 && (
        <section className={`${styles.card} ${print.noPrint}`}>
          <h2>Notas que deram baixa</h2>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Nota</th>
                  <th>Emitida em</th>
                  <th>Baixa em</th>
                  <th>Produtos do pedido</th>
                  <th>Quantidade (un)</th>
                </tr>
              </thead>
              <tbody>
                {order.invoices.map((invoice) => (
                  <tr key={invoice.id}>
                    <td>
                      <Link href={`/notas/${invoice.id}`}>
                        nº {invoice.number}, série {invoice.series}
                      </Link>
                    </td>
                    <td>{day(invoice.issuedAt)}</td>
                    <td>{instant(invoice.receivedAt)}</td>
                    <td className={calc.number}>{invoice.products}</td>
                    <td className={calc.number}>{number(invoice.quantity)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      )}

      <section className={`${styles.card} ${print.noPrint}`}>
        <h2>Histórico</h2>
        <ul>
          {order.events.map((event, index) => (
            <li key={index}>
              {instant(event.at)}: {eventText(event)}
              {event.userName && `, por ${event.userName}`}.
            </li>
          ))}
        </ul>
      </section>
    </>
  );
}
