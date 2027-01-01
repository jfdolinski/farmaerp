import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { DESTINATION_LABELS, payoutText } from "../../devolucoes/labels";
import { alertText, brl, dateTimeText, FISCAL_LABELS, PAYMENT_LABELS, SITUATION_LABELS } from "../labels";
import { itemAlerts } from "../item-alerts";
import { activeTab, TabItem, Tabs } from "../../shell/tabs";
import { getError } from "@farmaerp/error-catalog";
import { SaleAuditSection, type AuditEvent } from "./audit";
import { SaleDeliverySection, type SaleDeliveryInfo } from "./delivery";
import { NfceResendSection, type NfceResendInfo } from "./nfce-resend";
import { SaleEmailSection, type SaleEmailInfo } from "./email";
import { SalePrintsSection, type SalePrint } from "./prints";

export const metadata: Metadata = { title: "Venda · Suri" };

type Params = Promise<{ id: string }>;

const percent = (value: number) => `${value.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`;

interface SaleDetail {
  id: string;
  code: string;
  branch_name: string;
  terminal_name: string;
  sold_at: string;
  received_at: string;
  operator_name: string;
  seller_name: string | null;
  quote_id: string | null;
  quote_code: string | null;
  returns: {
    id: string;
    code: string;
    returned_at: string;
    total: number;
    destination: string;
    reason: string;
    paid: boolean;
  }[];
  customer_name: string | null;
  customer_code: number | null;
  fiscal_model: string | null;
  fiscal_status: string;
  /** normal, partially_returned, returned ou canceled. */
  situation: string;
  canceled_at: string | null;
  cancel_reason: string | null;
  /** Linha do tempo da venda (aba Auditoria). */
  audit: AuditEvent[];
  /** Pedido ao caixa para reenviar a nota. */
  nfce_resend: NfceResendInfo | null;
  /** Por que a nota não saiu, como o caixa mandou (código do catálogo e detalhe técnico). */
  nfce_pending: { code: string; detail: string | null; at: string } | null;
  /** CPF ou CNPJ na nota, mascarado. */
  invoice_document?: string | null;
  nfce: {
    id: string;
    model: string;
    series: number;
    number: number;
    access_key: string;
    environment: number;
    emission_type: number;
    status: string;
    protocol: string | null;
    status_code: string | null;
    reason: string | null;
    emitted_at: string;
    authorized_at: string | null;
  } | null;
  /** Impressão dos comprovantes, do mais novo para o mais antigo. */
  prints?: SalePrint[];
  /** Envio da compra ao cliente por e-mail (null quando a pessoa não vê). */
  email: SaleEmailInfo | null;
  /** Entrega pedida no caixa (null: venda sem entrega). */
  delivery: SaleDeliveryInfo | null;
  subtotal: number;
  discount_total: number;
  total: number;
  /** Margem da venda (null: feita com a margem mínima desligada, ou a pessoa não pode ver). */
  margin: { revenue: number; cost: number; margin: number | null; min: number; below: boolean; releasedByName: string | null } | null;
  coupon: string | null;
  items: {
    id: string;
    line: number;
    product_id: string;
    product_code: number;
    product_name: string;
    quantity: number;
    unit_price: number;
    central_price: number | null;
    discount: number;
    auto_discount: number;
    /** Parte do cupom de desconto neste item. */
    coupon_discount?: number;
    /** Parte do desconto DVA (verba da loja) neste item. */
    dva_discount?: number;
    discount_rules: { rule_id: string; name: string; amount: number }[];
    total: number;
    batches: { number: string; quantity: number }[];
    /** Orçamentos juntados no caixa: cada item com o vendedor e o orçamento de origem. */
    seller_name?: string | null;
    quote_code?: string | null;
  }[];
  payments: {
    method: string;
    amount: number;
    change: number;
    card_brand: string | null;
    authorization_code: string | null;
    agreement_name: string | null;
    agreement_registration: string | null;
    return_id: string | null;
    return_code: string | null;
  }[];
  alerts: { kind: string; line: number | null; detail: Record<string, unknown> }[];
  /** Itens sem tributação na central, enquanto a nota não saiu. */
  tax_problems?: { line: number; message: string | null }[];
}

/** Parte do desconto que não saiu da mão do operador: promoções, cupom e DVA. */
const notManual = (item: SaleDetail["items"][number]) => (item.auto_discount ?? 0) + (item.coupon_discount ?? 0) + (item.dva_discount ?? 0);
const quantityText = (value: number) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });

type SearchParams = Promise<{ aba?: string | string[] }>;

export default function SalePage({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a venda...</p>}>
        <SaleContent params={params} searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SaleContent({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  const { id } = await params;
  const path = `/vendas/${id}`;
  const user = await requireUser(path);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a venda...</p>}>
      <SaleData params={params} searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function SaleData({ params, searchParams, user }: { params: Params; searchParams: SearchParams; user: CurrentUser }) {
  const { id } = await params;
  const path = `/vendas/${id}`;
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Venda</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as vendas.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<SaleDetail>(`/admin/sales/${encodeURIComponent(id)}`);
  if (!result.ok) {
    redirectIfNeeded(result.error, path);
    return (
      <>
        <h1>Venda</h1>
        <ErrorNotice error={result.error} />
        <Link href="/vendas">Voltar para as vendas</Link>
      </>
    );
  }
  const sale = result.data;
  const itemProblems = [...itemAlerts(sale, alertText).values()].some((alert) => alert.problems.length > 0);
  const tabs: TabItem[] = [
    { id: "resumo", label: "Resumo" },
    { id: "itens", label: "Itens", count: sale.items.length, attention: itemProblems },
    { id: "pagamento", label: "Pagamento" },
    ...(sale.returns.length > 0 ? [{ id: "devolucoes", label: "Devoluções", count: sale.returns.length }] : []),
    { id: "auditoria", label: "Auditoria", attention: sale.alerts.length > 0 },
  ];
  const tab = activeTab(tabs, (await searchParams).aba);

  return (
    <>
      <div className={styles.header}>
        <h1>Venda {sale.code}</h1>
        <Link href="/vendas">Voltar para as vendas</Link>
      </div>
      <Tabs base={path} items={tabs} active={tab}>
        <SaleView sale={sale} tab={tab} />
      </Tabs>
    </>
  );
}

function SaleView({ sale, tab }: { sale: SaleDetail; tab: string }) {
  const late = new Date(sale.received_at).getTime() - new Date(sale.sold_at).getTime() > 10 * 60 * 1000;
  const alerts = itemAlerts(sale, alertText);
  return (
    <>
      {tab === "resumo" && (
        <>
          <section className={styles.card}>
            <p>
              {dateTimeText(sale.sold_at)} · {sale.branch_name} · {sale.terminal_name} · Operador: {sale.operator_name}
              {sale.seller_name && ` · Vendedor: ${sale.seller_name}`}
            </p>
            {sale.situation === "canceled" && (
              <p className={styles.warning}>
                Venda cancelada{sale.canceled_at ? ` em ${dateTimeText(sale.canceled_at)}` : ""}: {sale.cancel_reason}
              </p>
            )}
            {(sale.situation === "returned" || sale.situation === "partially_returned") && (
              <p className={styles.warning}>{SITUATION_LABELS[sale.situation]} (veja a aba Devoluções).</p>
            )}
            {sale.coupon && <p>Cupom: {sale.coupon}</p>}
            <p>
              Cliente:{" "}
              {sale.customer_name ? `${sale.customer_name} (código ${sale.customer_code})` : "Não identificado"}
            </p>
            {sale.invoice_document && <p>CPF/CNPJ na nota: {sale.invoice_document}</p>}
            <p>
              {FISCAL_LABELS[sale.fiscal_status] ?? sale.fiscal_status}
              {sale.fiscal_model && ` · modelo ${sale.fiscal_model === "65" ? "NFC-e" : "NF-e"}`}
            </p>
            {!sale.nfce && sale.nfce_pending && (
              <p className={styles.warning} id="nota-pendente-motivo">
                Motivo: {getError(sale.nfce_pending.code).message} {getError(sale.nfce_pending.code).action}
                {sale.nfce_pending.detail && ` (${sale.nfce_pending.detail})`} · código {sale.nfce_pending.code}
              </p>
            )}
            {sale.nfce && (
              <>
                <p>
                  {sale.nfce.model === "55" ? "NF-e" : "NFC-e"} série {sale.nfce.series} nº {sale.nfce.number}
                  {sale.nfce.environment === 2 && " (homologação, sem valor fiscal)"}
                  {sale.nfce.model !== "55" && sale.nfce.series === 999 && " · simulada, não enviada à Sefaz"} · chave{" "}
                  <code>{sale.nfce.access_key.replace(/(\d{4})(?=\d)/g, "$1 ")}</code>
                </p>
                {sale.nfce.protocol && sale.nfce.authorized_at && (
                  <p>
                    Protocolo {sale.nfce.protocol} em {dateTimeText(sale.nfce.authorized_at)}
                  </p>
                )}
                {sale.nfce.status !== "authorized" && sale.nfce.reason && (
                  <p className={styles.warning}>
                    Sefaz{sale.nfce.status_code ? ` (${sale.nfce.status_code})` : ""}: {sale.nfce.reason}
                  </p>
                )}
                <p>
                  <a href={`/vendas/${sale.id}/nfce`}>Baixar o XML</a>
                  {sale.nfce.model === "55" && sale.nfce.status === "authorized" && (
                    <>
                      {" "}
                      · <a href={`/notas-fiscais/${sale.nfce.id}/danfe`}>DANFE (A4)</a>
                    </>
                  )}
                </p>
              </>
            )}
            {sale.nfce_resend && (
              <NfceResendSection
                saleId={sale.id}
                info={{
                  ...sale.nfce_resend,
                  last: sale.nfce_resend.last && {
                    ...sale.nfce_resend.last,
                    result_message: sale.nfce_resend.last.result_code ? getError(sale.nfce_resend.last.result_code).message : null,
                  },
                }}
              />
            )}
            {sale.quote_id && (
              <p>
                Veio do orçamento <Link href={`/orcamentos/${sale.quote_id}`}>{sale.quote_code}</Link>
              </p>
            )}
            {late && (
              <p className={styles.hint}>
                Chegou à central em {dateTimeText(sale.received_at)} (o terminal estava sem internet).
              </p>
            )}
          </section>

          <SalePrintsSection prints={sale.prints ?? []} />

          {sale.delivery && <SaleDeliverySection delivery={sale.delivery} />}

          {sale.email && sale.customer_name && <SaleEmailSection saleId={sale.id} info={sale.email} />}

        </>
      )}

      {tab === "itens" && (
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
                {sale.items.map((item) => (
                  <tr key={item.id} className={alerts.get(item.line)?.problems.length ? styles.alertRow : undefined}>
                    <td>{item.line}</td>
                    <td>
                      <Link href={`/produtos/${item.product_id}`}>
                        {item.product_code} · {item.product_name}
                      </Link>
                      {alerts.get(item.line)?.problems.map((problem, index) => (
                        <small key={index} className={styles.alertText}>
                          {problem}
                        </small>
                      ))}
                      {alerts.get(item.line)?.fixed && (
                        <small className={styles.hint}>
                          A tributação já está certa na central. Peça ao caixa para reenviar a nota.
                        </small>
                      )}
                      {item.batches.length > 0 && (
                        <small className={styles.hint}>
                          Lotes:{" "}
                          {item.batches.map((batch) => `${batch.number} (${quantityText(batch.quantity)})`).join(", ")}
                        </small>
                      )}
                      {item.seller_name && (item.seller_name !== sale.seller_name || item.quote_code) && (
                        <small className={styles.hint}>
                          {" "}
                          Vendedor: {item.seller_name}
                          {item.quote_code && ` · orçamento ${item.quote_code}`}
                        </small>
                      )}
                    </td>
                    <td>{quantityText(item.quantity)}</td>
                    <td>{brl(item.unit_price)}</td>
                    <td>
                      {item.discount > 0 ? brl(item.discount) : "—"}
                      {(item.discount_rules ?? []).map((rule) => (
                        <small key={rule.rule_id}>
                          {rule.name}: {brl(rule.amount)}
                        </small>
                      ))}
                      {(item.coupon_discount ?? 0) > 0 && <small>Cupom: {brl(item.coupon_discount ?? 0)}</small>}
                      {(item.dva_discount ?? 0) > 0 && <small>DVA: {brl(item.dva_discount ?? 0)}</small>}
                      {item.discount - notManual(item) > 0.004 && notManual(item) > 0 && <small>Manual: {brl(item.discount - notManual(item))}</small>}
                    </td>
                    <td>{brl(item.total)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
          <p>
            Subtotal {brl(sale.subtotal)} · Descontos {brl(sale.discount_total)} ·{" "}
            <strong>Total {brl(sale.total)}</strong>
          </p>
          {sale.margin && (
            <p>
              {sale.margin.margin === null
                ? "Margem: sem custo conhecido nos itens."
                : `Margem ${percent(sale.margin.margin)} (custo médio ${brl(sale.margin.cost)} sobre ${brl(sale.margin.revenue)} vendidos) · mínimo da loja ${percent(sale.margin.min)}`}
              {sale.margin.below &&
                (sale.margin.releasedByName ? ` · abaixo do mínimo, liberada por ${sale.margin.releasedByName}` : " · abaixo do mínimo, sem liberação")}
            </p>
          )}
        </section>
      )}

      {tab === "pagamento" && (
        <section className={styles.card}>
          <h2>Pagamento</h2>
          <ul className={styles.bullets}>
            {sale.payments.map((payment, index) => (
              <li key={index}>
                {PAYMENT_LABELS[payment.method] ?? payment.method}: {brl(payment.amount)}
                {payment.change > 0 && ` (troco ${brl(payment.change)})`}
                {payment.card_brand && ` · ${payment.card_brand}`}
                {payment.authorization_code && ` · autorização ${payment.authorization_code}`}
                {payment.agreement_name && ` · ${payment.agreement_name}`}
                {payment.agreement_registration && ` · matrícula ${payment.agreement_registration}`}
                {payment.return_id && (
                  <>
                    {" · "}
                    <Link href={`/devolucoes/${payment.return_id}`}>{payment.return_code}</Link>
                  </>
                )}
              </li>
            ))}
          </ul>
        </section>
      )}

      {tab === "auditoria" && <SaleAuditSection events={sale.audit} />}

      {tab === "devolucoes" && (
        <section className={styles.card}>
          <h2>Devoluções</h2>
          <ul className={styles.bullets}>
            {sale.returns.map((refund) => (
              <li key={refund.id}>
                <Link href={`/devolucoes/${refund.id}`}>{refund.code}</Link> · {dateTimeText(refund.returned_at)} ·{" "}
                {brl(refund.total)} · {DESTINATION_LABELS[refund.destination] ?? refund.destination} (
                {payoutText(refund.destination, refund.paid).toLowerCase()}) · {refund.reason}
              </li>
            ))}
          </ul>
        </section>
      )}
    </>
  );
}
