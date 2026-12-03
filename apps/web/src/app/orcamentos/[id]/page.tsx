import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { brl, dateTimeText } from "../../vendas/labels";
import { QUOTE_STATUS_LABELS } from "../labels";

export const metadata: Metadata = { title: "Orçamento · Suri" };

/** Telefone com DDD: (41) 99999-0000 ou (41) 3333-4444. */
function phoneText(digits: string): string {
  const match = /^(\d{2})(\d{4,5})(\d{4})$/.exec(digits);
  return match ? `(${match[1]}) ${match[2]}-${match[3]}` : digits;
}

type Params = Promise<{ id: string }>;

interface QuoteDetail {
  id: string;
  code: string;
  branch_name: string;
  /** Vazios no pedido do Flow (sem terminal nem vendedor). */
  terminal_name: string | null;
  seller_name: string | null;
  customer_name: string | null;
  customer_code: number | null;
  card_number: number | null;
  source: "pdv" | "flow";
  external_id: string | null;
  fulfillment: "pickup" | "delivery" | null;
  delivery_address: string | null;
  prepaid: boolean;
  customer_note: string | null;
  contact_name: string | null;
  contact_phone: string | null;
  status: string;
  quoted_at: string;
  expires_at: string;
  subtotal: number;
  discount_total: number;
  total: number;
  replaced_by_code: string | null;
  sale_id: string | null;
  sale_code: string | null;
  items: {
    line: number;
    product_id: string;
    product_code: number;
    product_name: string;
    quantity: number;
    unit_price: number;
    discount: number;
    total: number;
    released_by_name: string | null;
    release_reason: string | null;
  }[];
}

const quantityText = (value: number) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });

export default function QuotePage({ params }: { params: Params }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o orçamento...</p>}>
        <QuoteContent params={params} />
      </Suspense>
    </main>
  );
}

async function QuoteContent({ params }: { params: Params }) {
  const { id } = await params;
  const user = await requireUser(`/orcamentos/${id}`);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o orçamento...</p>}>
      <QuoteData params={params} user={user} />
    </Shell>
  );
}

async function QuoteData({ params, user }: { params: Params; user: CurrentUser }) {
  const { id } = await params;
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Orçamento</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os orçamentos.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<QuoteDetail>(`/admin/quotes/${encodeURIComponent(id)}`);
  if (!result.ok) redirectIfNeeded(result.error, `/orcamentos/${id}`);
  return (
    <>
      <p>
        <Link href="/orcamentos">Voltar para os orçamentos</Link>
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && <QuoteView quote={result.data} />}
    </>
  );
}

function QuoteView({ quote }: { quote: QuoteDetail }) {
  return (
    <>
      <h1>Orçamento {quote.code}</h1>
      <section className={styles.card}>
        <p>
          {dateTimeText(quote.quoted_at)} · {quote.branch_name} ·{" "}
          {quote.source === "flow" ? `Pedido do Flow ${quote.external_id}` : `${quote.terminal_name} · Vendedor: ${quote.seller_name}`}
        </p>
        {quote.source === "flow" && (
          <p>
            {quote.fulfillment === "delivery" ? `Entrega em ${quote.delivery_address}` : "Retirada na loja"} ·{" "}
            {quote.prepaid ? "já pago no Flow" : "pagamento na loja ou na entrega"}
            {quote.contact_phone && ` · Telefone ${phoneText(quote.contact_phone)}`}
            {quote.customer_note && ` · Observação: ${quote.customer_note}`}
          </p>
        )}
        <p>
          Cliente:{" "}
          {quote.customer_name
            ? quote.customer_code === null
              ? `${quote.customer_name} (sem cadastro)`
              : `${quote.customer_name} (código ${quote.customer_code})`
            : "Não identificado"}
          {quote.card_number !== null && ` · Plaquinha ${quote.card_number}`}
        </p>
        <p>
          <strong>{QUOTE_STATUS_LABELS[quote.status] ?? quote.status}</strong> · vale até {dateTimeText(quote.expires_at)}
          {quote.replaced_by_code && ` · a plaquinha passou para o orçamento ${quote.replaced_by_code}`}
          {quote.sale_id && (
            <>
              {" · "}
              <Link href={`/vendas/${quote.sale_id}`}>Venda {quote.sale_code}</Link>
            </>
          )}
        </p>
      </section>
      <section className={styles.card}>
        <h2>Itens</h2>
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>#</th>
                <th>Produto</th>
                <th>Quantidade</th>
                <th>Preço</th>
                <th>Desconto</th>
                <th>Total</th>
              </tr>
            </thead>
            <tbody>
              {quote.items.map((item) => (
                <tr key={item.line}>
                  <td>{item.line}</td>
                  <td>
                    <Link href={`/produtos/${item.product_id}`}>
                      {item.product_code} · {item.product_name}
                    </Link>
                  </td>
                  <td>{quantityText(item.quantity)}</td>
                  <td>{brl(item.unit_price)}</td>
                  <td>
                    {item.discount > 0 ? brl(item.discount) : "—"}
                    {item.released_by_name && (
                      <small className={styles.hint}>
                        Liberado por {item.released_by_name}: {item.release_reason}
                      </small>
                    )}
                  </td>
                  <td>{brl(item.total)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
        <p>
          Subtotal {brl(quote.subtotal)} · Descontos {brl(quote.discount_total)} · <strong>Total {brl(quote.total)}</strong>
        </p>
        <p className={styles.hint}>No caixa, o preço é recalculado com as condições da hora da venda.</p>
      </section>
    </>
  );
}
