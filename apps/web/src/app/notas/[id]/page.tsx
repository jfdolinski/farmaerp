import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { cnpjText } from "../../fornecedores/format";
import styles from "../../terminais/page.module.css";
import { kindLabel } from "../../produtos/kinds";
import {
  costText,
  dateTimeText,
  dayText,
  keyText,
  moneyText,
  percentText,
  quantityText,
  REASON_LABELS,
  SOURCE_LABELS,
  STATUS_LABELS,
  CONFIRMATION_LABELS,
  ARRIVAL_LABELS,
} from "../format";
import { ReturnsSection, type ReturnNfe, type Returns } from "./returns";
import { type Checkin, CheckinSection } from "../checkin";
import { type ItemOperations, ItemOperationsSection } from "../item-operations";
import { type OperationConfirmation, OperationConfirmationSection } from "../operation-confirmation";
import { type Payable, PayableSection } from "../payable";
import { type PriceUpdate, PricesSection } from "../prices";
import type { EntryTrust } from "../trust";
import { TrustNotice } from "../trust-notice";
import { COMPETITOR_PERMISSION, type CompetitorResult } from "../../produtos/competitor-prices";
import { activeTab, TabItem, Tabs } from "../../shell/tabs";
import type { PurchaseCorrection } from "../correction-ui";
import { CorrectionSection } from "./correction";
import {
  BatchForm,
  CancelForm,
  DiscardForm,
  FractionForm,
  ItemActions,
  PostForm,
  ReleaseCostForm,
  ReverseForm,
} from "../ui";
import {
  AuditEntry,
  AuditSection,
  BatchesSection,
  ContentNotice,
  Installment,
  InstallmentsSection,
  ItemTaxes,
  itemContent,
  NoteDataSection,
} from "./xml-sections";

export const metadata: Metadata = { title: "Nota de compra · Suri" };

interface Posting {
  fraction: string | null;
  stock_quantity: string | null;
  unit_cost: string | null;
  average_cost: string | null;
  new_average_cost: string | null;
  tolerance: string | null;
  difference_percent: string | null;
  cost_status: string;
  batch_status: string;
  batch_required: boolean | null;
  release: { reason: string; releasedBy: string; releasedAt: string; tolerance: number } | null;
}

interface InvoiceEvent {
  kind: "posted" | "reversed" | "cancelled";
  reason: string | null;
  created_at: string;
  user_name: string | null;
}

interface InvoiceItem {
  id: string;
  item_number: number;
  supplier_code: string;
  barcode: string | null;
  description: string;
  ncm: string | null;
  cfop: string;
  unit: string;
  quantity: string;
  unit_price: string;
  products_value: string;
  discount_value: string;
  st_value: string;
  ipi_value: string;
  anvisa_code: string | null;
  pmc: string | null;
  product_id: string | null;
  product_code: string | null;
  product_name: string | null;
  match_source: string | null;
  /** Tipo do produto ligado (consumo interno e brinde entram sem estoque). */
  product_kind: string | null;
  fraction: string | null;
  stock_quantity: string | null;
  catalog_ms: string | null;
  ms_differs: boolean;
  sale_price: string | null;
  pmc_below_price: boolean;
  batches: { number: string; quantity: number; manufacturedOn: string | null; expiresOn: string; barcode: string | null }[];
  posting: Posting | null;
}

interface InvoiceDetail {
  id: string;
  branch_id: string;
  branch_name: string;
  supplier_id: string;
  supplier_name: string;
  emitter_cnpj: string;
  access_key: string;
  series: number;
  number: string;
  issued_at: string;
  authorized_at: string;
  protocol_number: string;
  environment: number;
  products_total: string;
  discount_total: string;
  freight_total: string;
  insurance_total: string;
  other_total: string;
  ipi_total: string;
  st_total: string;
  invoice_total: string;
  status: string;
  not_postable_reason: string | null;
  can_manage: boolean;
  can_post: boolean;
  can_override_cost: boolean;
  can_cancel: boolean;
  can_negative_stock: boolean;
  cancel_reason: string | null;
  cancelled_by_name: string | null;
  returns: Returns;
  return_nfes: ReturnNfe[];
  can_issue_nfe: boolean;
  source: string;
  confirmation: string;
  confirmation_required: boolean;
  confirmed_at: string | null;
  confirmation_message: string | null;
  cancelled_at: string | null;
  items: InvoiceItem[];
  events: InvoiceEvent[];
  content: Record<string, unknown> | null;
  content_read_at: string | null;
  content_error: string | null;
  installments: Installment[];
  audit: AuditEntry[];
  /** Entrada confiável (nulo fora da conferência). */
  trust?: EntryTrust | null;
}

type Params = Promise<{ id: string }>;

type SearchParams = Promise<{ aba?: string | string[] }>;

export default function InvoicePage({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando nota...</p>}>
        <InvoiceContent params={params} searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function InvoiceContent({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  const { id } = await params;
  const path = `/notas/${id}`;
  const user = await requireUser(path);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando nota...</p>}>
      <InvoiceData params={params} searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function InvoiceData({ params, searchParams, user }: { params: Params; searchParams: SearchParams; user: CurrentUser }) {
  const { id } = await params;
  const path = `/notas/${id}`;

  if (!can(user, "purchases.view") && !can(user, "purchases.manage")) {
    return (
      <>
        <h1>Nota de compra</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de compra.</p>
        </section>
      </>
    );
  }

  const [result, correctionResult, checkinResult, payableResult, pricesResult, confirmationResult, operationsResult] = await Promise.all([
    apiFetch<InvoiceDetail>(`/admin/purchase-invoices/${encodeURIComponent(id)}`),
    apiFetch<{ correction: PurchaseCorrection | null; email_enabled: boolean }>(`/admin/purchase-invoices/${encodeURIComponent(id)}/correction`),
    apiFetch<Checkin>(`/admin/purchase-invoices/${encodeURIComponent(id)}/checkin`),
    apiFetch<Payable>(`/admin/purchase-invoices/${encodeURIComponent(id)}/payable`),
    apiFetch<PriceUpdate>(`/admin/purchase-invoices/${encodeURIComponent(id)}/prices`),
    apiFetch<OperationConfirmation>(`/admin/purchase-invoices/${encodeURIComponent(id)}/operation-confirmation`),
    apiFetch<ItemOperations>(`/admin/purchase-invoices/${encodeURIComponent(id)}/operations`),
  ]);
  const confirmation = confirmationResult.ok ? confirmationResult.data : null;
  const operations = operationsResult.ok ? operationsResult.data : null;
  const prices = pricesResult.ok ? pricesResult.data : null;
  const payable = payableResult.ok ? payableResult.data : null;
  const checkin = checkinResult.ok ? checkinResult.data : null;
  const checkedIn = checkin?.status === "done" || checkin?.status === "accepted";
  const correction = correctionResult.ok ? correctionResult.data.correction : null;
  const emailEnabled = correctionResult.ok && correctionResult.data.email_enabled;
  if (!result.ok) {
    redirectIfNeeded(result.error, path);
    return (
      <>
        <h1>Nota de compra</h1>
        <ErrorNotice error={result.error} />
        <Link href="/notas">Voltar para notas</Link>
      </>
    );
  }
  const invoice = result.data;
  const reviewing = invoice.status === "review" && invoice.can_manage;
  const pending = invoice.items.filter((item) => !item.product_id).length;
  const blockers = [
    ...(invoice.confirmation_required && invoice.confirmation !== "confirmed"
      ? [
          invoice.confirmation === "pending"
            ? "A nota ainda não foi confirmada pela Sefaz. Com o download automático ligado na filial, a confirmação chega sozinha em alguns minutos."
            : `A Sefaz não confirmou esta nota: ${invoice.confirmation_message ?? "o XML é diferente do autorizado"}`,
        ]
      : []),
    ...invoice.items.flatMap((item) => postingBlockers(item)),
    ...(checkedIn
      ? []
      : [
          checkin?.status === "divergent"
            ? "A conferência (check-in) não bateu: conte de novo ou aceite a divergência na aba Conferência."
            : "Faça a conferência (check-in) da mercadoria na aba Conferência.",
        ]),
    ...(checkedIn && !payable?.confirmed ? ["Confirme o contas a pagar na aba Contas a pagar: a confirmação já lança a nota."] : []),
  ];
  const tabs: TabItem[] = [
    { id: "resumo", label: "Resumo", attention: invoice.status === "review" && blockers.length > 0 },
    { id: "itens", label: "Itens", count: invoice.items.length, attention: reviewing && pending > 0 },
    ...(invoice.status === "review" || checkin?.status
      ? [{
          id: "conferencia",
          label: "Conferência",
          attention: invoice.status === "review" && !checkedIn && !checkin?.blocker,
        }]
      : []),
    // Depois da conferência: a Confirmação da Operação na Sefaz. Chama a atenção quando depende de um clique.
    ...(confirmation && (checkedIn || confirmation.status)
      ? [{
          id: "confirmacao",
          label: "Confirmação",
          attention: confirmation.can_confirm && confirmation.status !== "queued",
        }]
      : []),
    ...(checkedIn || payable?.confirmed
      ? [{ id: "pagar", label: "Contas a pagar", attention: invoice.status === "review" && checkedIn && !!payable?.can_confirm }]
      : []),
    ...(prices?.posted
      ? [{
          id: "precos",
          label: "Preços",
          // Os que estão no intervalo da estrutura ficam com o preço de hoje: não são pendência.
          count: prices.items.filter((item) => !item.in_range).length || undefined,
          attention: prices.can_apply && prices.items.some((item) => !item.in_range),
        }]
      : []),
    { id: "dados", label: "Dados da nota" },
    ...(invoice.returns.can_return || invoice.returns.returns.length > 0
      ? [{ id: "devolucoes", label: "Devoluções", count: invoice.returns.returns.length }]
      : []),
    ...(correction
      ? [{
          id: "correcao",
          label: "Carta de correção",
          attention: correction.status === "open" || correction.overdue || correction.status === "received",
        }]
      : []),
    { id: "auditoria", label: "Auditoria" },
  ];
  const tab = activeTab(tabs, (await searchParams).aba);
  // Preços da concorrência dos produtos da atualização de preços: uma consulta ao Catálogo, na hora.
  const competitors =
    tab === "precos" && prices?.posted && prices.items.length > 0 && can(user, COMPETITOR_PERMISSION)
      ? await apiFetch<CompetitorResult>("/catalog/competitor-prices", {
          method: "POST",
          body: { productIds: prices.items.map((item) => item.product_id).slice(0, 200), branchId: invoice.branch_id },
          timeoutMs: 20_000,
        })
      : null;
  const totals: [string, string][] = [
    ["Produtos", invoice.products_total],
    ["Desconto", invoice.discount_total],
    ["Frete", invoice.freight_total],
    ["Seguro", invoice.insurance_total],
    ["Outras despesas", invoice.other_total],
    ["IPI", invoice.ipi_total],
    ["ICMS ST", invoice.st_total],
  ];

  return (
    <>
      <div className={styles.header}>
        <h1>
          Nota {invoice.number} / {invoice.series}
        </h1>
        <Link href="/notas">Voltar para notas</Link>
      </div>

      <Tabs base={path} items={tabs} active={tab}>
        {tab === "resumo" && (
          <>
            <section className={styles.card}>
              <h2>{invoice.supplier_name}</h2>
              <p className={styles.hint}>
                <Link href={`/fornecedores/${invoice.supplier_id}`}>CNPJ {cnpjText(invoice.emitter_cnpj)}</Link> · Para{" "}
                {invoice.branch_name} · Emitida em {dateTimeText(invoice.issued_at)} · Protocolo{" "}
                {invoice.protocol_number}
              </p>
              <p className={styles.hint}>Chave {keyText(invoice.access_key)}</p>
              {invoice.environment === 2 && (
                <p className={styles.warning} role="status">
                  Nota do ambiente de teste da Sefaz. Só a homologação aceita notas assim.
                </p>
              )}
              <p>
                <strong>{STATUS_LABELS[invoice.status] ?? invoice.status}</strong>
                {invoice.status === "review" &&
                  (pending > 0
                    ? ` · ${pending} de ${invoice.items.length} itens a conferir`
                    : " · Todos os itens ligados")}
              </p>
              {invoice.trust && <TrustNotice trust={invoice.trust} />}
              {invoice.events.length > 0 && (
                <ul className={`${styles.hint} ${styles.bullets}`}>
                  {invoice.events.map((event) => (
                    <li key={`${event.kind}-${event.created_at}`}>
                      {EVENT_LABELS[event.kind]} por {event.user_name ?? "usuário"} em {dateTimeText(event.created_at)}
                      {event.reason && `: ${event.reason}`}
                    </li>
                  ))}
                </ul>
              )}
              {invoice.cancelled_by_name && (
                <p className={styles.warning} role="status">
                  Cancelada por {invoice.cancelled_by_name}: {invoice.cancel_reason}. A nota fica guardada e o mesmo XML
                  não entra de novo.
                </p>
              )}
              {invoice.cancelled_at && (
                <p className={styles.warning} role="alert">
                  {invoice.status === "posted"
                    ? `O emitente cancelou esta nota em ${dateTimeText(invoice.cancelled_at)}, depois do lançamento. Confira com o fornecedor e, se for o caso, estorne o lançamento.`
                    : `O emitente cancelou esta nota em ${dateTimeText(invoice.cancelled_at)}. Ela não pode mais ser lançada.`}
                </p>
              )}
              {invoice.status !== "cancelled" && (
                <p
                  className={
                    invoice.confirmation === "confirmed"
                      ? styles.success
                      : invoice.confirmation === "pending"
                        ? styles.hint
                        : styles.warning
                  }
                >
                  {invoice.confirmation_message
                    ? invoice.confirmation_message.replace(/\.$/, "")
                    : (CONFIRMATION_LABELS[invoice.confirmation] ?? invoice.confirmation)}
                  {invoice.confirmed_at && ` em ${dateTimeText(invoice.confirmed_at)}`}
                  {`. Chegou por ${ARRIVAL_LABELS[invoice.source] ?? invoice.source}`}
                  {invoice.confirmation === "pending" &&
                    !invoice.confirmation_required &&
                    ". Fora da produção, a confirmação não é exigida para lançar"}
                  .
                </p>
              )}
              {invoice.not_postable_reason && (
                <p className={styles.warning}>
                  {REASON_LABELS[invoice.not_postable_reason] ?? invoice.not_postable_reason}
                </p>
              )}
              <ContentNotice content={invoice.content} error={invoice.content_error} />
              <div className={styles.tableWrap}>
                <table>
                  <tbody>
                    {totals
                      .filter(([, value]) => Number(value) !== 0)
                      .map(([label, value]) => (
                        <tr key={label}>
                          <th scope="row">{label}</th>
                          <td>{moneyText(value)}</td>
                        </tr>
                      ))}
                    <tr>
                      <th scope="row">Total da nota</th>
                      <td>
                        <strong>{moneyText(invoice.invoice_total)}</strong>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </section>

            {invoice.status === "review" && invoice.can_post && (
              <section className={styles.card}>
                <h2>Lançamento</h2>
                <PostForm invoiceId={invoice.id} blockers={blockers} />
              </section>
            )}

            {invoice.status === "posted" && invoice.can_post && (
              <section className={styles.card}>
                <ReverseForm invoiceId={invoice.id} canNegative={invoice.can_negative_stock} />
              </section>
            )}

            {invoice.can_cancel && invoice.status !== "cancelled" && (
              <section className={styles.card}>
                <CancelForm
                  invoiceId={invoice.id}
                  posted={invoice.status === "posted"}
                  canNegative={invoice.can_negative_stock}
                />
              </section>
            )}

            {invoice.can_manage && invoice.status !== "posted" && !invoice.cancelled_by_name && (
              <section className={styles.card}>
                <DiscardForm invoiceId={invoice.id} />
              </section>
            )}
          </>
        )}

        {tab === "itens" && (
          <section className={styles.card}>
            <h2>Itens</h2>
            {invoice.items.map((item) => (
              <div
                key={item.id}
                className={item.product_id ? styles.device : `${styles.device} ${styles.deviceUnlinked}`}
              >
                <div className={styles.inline}>
                  <strong>
                    {item.item_number}. {item.description}
                  </strong>
                </div>
                <p className={styles.hint}>
                  {[
                    `Código ${item.supplier_code}`,
                    item.barcode && `EAN ${item.barcode}`,
                    item.ncm && `NCM ${item.ncm}`,
                    `CFOP ${item.cfop}`,
                    `${quantityText(item.quantity)} ${item.unit} × ${moneyText(item.unit_price)} = ${moneyText(item.products_value)}`,
                  ]
                    .filter(Boolean)
                    .join(" · ")}
                </p>
                {item.product_id ? (
                  <p>
                    <Link href={`/produtos/${item.product_id}`}>
                      {item.product_code} · {item.product_name}
                    </Link>
                    <small className={styles.hint}>
                      {" "}
                      {SOURCE_LABELS[item.match_source ?? ""] ?? ""} · Fracionamento {quantityText(item.fraction)} ·{" "}
                      Quantidade no estoque: {quantityText(item.stock_quantity)}
                    </small>
                    {item.product_kind && item.product_kind !== "resale" && (
                      <small className={styles.warning}>
                        {" "}
                        {kindLabel(item.product_kind)}
                        {item.product_kind === "internal_use" || item.product_kind === "gift" ? ": entra com custo, sem somar estoque" : ""}
                      </small>
                    )}
                  </p>
                ) : (
                  <p className={styles.warning}>Sem produto ligado.</p>
                )}
                {item.batches.length > 0 && (
                  <p className={styles.hint}>
                    Lotes:{" "}
                    {item.batches
                      .map(
                        (batch) =>
                          `${batch.number} (${quantityText(batch.quantity)}, validade ${dayText(batch.expiresOn)}${batch.barcode ? `, código ${batch.barcode}` : ""})`,
                      )
                      .join(", ")}
                    {item.posting?.batch_status === "not_required" &&
                      ". O produto não controla lote nesta filial, então os lotes da nota não entram no estoque."}
                  </p>
                )}
                {item.ms_differs && (
                  <p className={styles.warning}>
                    O registro na Anvisa da nota ({item.anvisa_code}) é diferente do Catálogo ({item.catalog_ms}).
                  </p>
                )}
                {item.pmc_below_price && (
                  <p className={styles.warning}>
                    O PMC da nota ({moneyText(item.pmc)}) é menor que o preço de venda ({moneyText(item.sale_price)}).
                  </p>
                )}
                <ItemTaxes det={itemContent(invoice.content, item.item_number)} />
                {item.posting && invoice.status !== "cancelled" && <CostLine posting={item.posting} />}
                {item.posting && invoice.status !== "cancelled" && <BatchLine item={item} />}
                {reviewing && item.posting?.batch_required && (
                  <BatchForm
                    itemId={item.id}
                    invoiceId={invoice.id}
                    unit={item.unit}
                    batches={item.batches}
                    open={item.posting.batch_status === "missing"}
                  />
                )}
                {invoice.status === "review" && invoice.can_override_cost && item.posting?.cost_status === "locked" && (
                  <ReleaseCostForm itemId={item.id} invoiceId={invoice.id} />
                )}
                {invoice.status === "posted" && invoice.can_post && item.product_id && item.fraction && (
                  <FractionForm
                    itemId={item.id}
                    invoiceId={invoice.id}
                    unit={item.unit}
                    quantity={item.quantity}
                    fraction={item.fraction}
                    canNegative={invoice.can_negative_stock}
                  />
                )}
                {reviewing && <ItemActions item={item} invoiceId={invoice.id} />}
              </div>
            ))}
          </section>
        )}
        {tab === "itens" && operations && <ItemOperationsSection invoiceId={invoice.id} data={operations} />}

        {tab === "dados" && (
          <>
            {invoice.content && <NoteDataSection content={invoice.content} />}

            <InstallmentsSection installments={invoice.installments} read={invoice.content !== null} />

            <BatchesSection
              rows={invoice.items.flatMap((item) =>
                item.batches.map((batch) => ({
                  itemNumber: item.item_number,
                  description: item.description,
                  unit: item.unit,
                  ...batch,
                })),
              )}
            />
          </>
        )}

        {tab === "devolucoes" && (
          <ReturnsSection
            invoiceId={invoice.id}
            data={invoice.returns}
            nfes={invoice.return_nfes}
            canIssueNfe={invoice.can_issue_nfe}
            values={Object.fromEntries(
              invoice.items.map((item) => [
                item.id,
                { products: Number(item.products_value), entered: Number(item.posting?.stock_quantity ?? 0) },
              ]),
            )}
          />
        )}

        {tab === "correcao" && correction && (
          <CorrectionSection invoiceId={invoice.id} correction={correction} emailEnabled={emailEnabled} canWhatsapp={can(user, "whatsapp.send")} />
        )}
        {tab === "conferencia" && checkin && <CheckinSection invoiceId={invoice.id} checkin={checkin} />}
        {tab === "conferencia" && !checkinResult.ok && <ErrorNotice error={checkinResult.error} />}
        {tab === "confirmacao" && confirmation && <OperationConfirmationSection invoiceId={invoice.id} confirmation={confirmation} />}
        {tab === "pagar" && payable && <PayableSection invoiceId={invoice.id} payable={payable} checkedIn={checkedIn} />}
        {tab === "pagar" && !payableResult.ok && <ErrorNotice error={payableResult.error} />}
        {tab === "precos" && prices && <PricesSection invoiceId={invoice.id} update={prices} competitors={competitors} userId={user.userId} />}
        {tab === "precos" && !pricesResult.ok && <ErrorNotice error={pricesResult.error} />}
        {tab === "auditoria" && <AuditSection audit={invoice.audit} />}
      </Tabs>
    </>
  );
}

const EVENT_LABELS: Record<InvoiceEvent["kind"], string> = {
  posted: "Lançada",
  reversed: "Estornada",
  cancelled: "Cancelada",
};

const BATCH_PROBLEMS: Record<string, string> = {
  missing: "Este produto exige lote nesta filial: informe os lotes do item.",
  mismatch: "A soma dos lotes é diferente da quantidade do item na nota.",
  expired: "Há lote vencido neste item. Produto vencido não entra no estoque.",
};

function postingBlockers(item: InvoiceItem): string[] {
  const label = `Item ${item.item_number}`;
  if (!item.posting || item.posting.cost_status === "no_product") return [`${label}: ligar a um produto.`];
  const found: string[] = [];
  if (item.posting.cost_status === "locked") found.push(`${label}: custo acima da tolerância, precisa ser liberado.`);
  if (item.posting.cost_status === "invalid") found.push(`${label}: quantidade da nota não dá estoque.`);
  const batch = BATCH_PROBLEMS[item.posting.batch_status];
  if (batch) found.push(`${label}: ${batch.charAt(0).toLowerCase()}${batch.slice(1)}`);
  return found;
}

/** Custo da entrada contra o médio da filial, e o que isso significa para o lançamento. */
function CostLine({ posting }: { posting: Posting }) {
  if (posting.cost_status === "no_product" || posting.unit_cost === null) return null;
  if (posting.cost_status === "posted") {
    return (
      <p className={styles.hint}>
        Entrou a {costText(posting.unit_cost)} por unidade.{" "}
        {posting.average_cost === null
          ? `O custo médio passou a ser ${costText(posting.new_average_cost)}.`
          : `Custo médio de ${costText(posting.average_cost)} para ${costText(posting.new_average_cost)}.`}
      </p>
    );
  }
  const base = `Custo por unidade: ${costText(posting.unit_cost)}`;
  if (posting.cost_status === "first_entry") {
    return <p className={styles.hint}>{base}. Primeira entrada nesta filial: este custo passa a ser o custo médio.</p>;
  }
  const comparison = `${base} · Custo médio: ${costText(posting.average_cost)}${
    posting.difference_percent === null ? "" : ` (${percentText(posting.difference_percent)})`
  }`;
  if (posting.cost_status === "locked") {
    return (
      <p className={styles.warning}>
        {comparison}. Passou da tolerância de {quantityText(posting.tolerance)}% e precisa ser liberado por quem pode
        liberar custo.
      </p>
    );
  }
  if (posting.cost_status === "released" && posting.release) {
    return (
      <p className={styles.success}>
        {comparison}. Liberado por {posting.release.releasedBy} em {dateTimeText(posting.release.releasedAt)}:{" "}
        {posting.release.reason}
      </p>
    );
  }
  if (posting.cost_status === "no_rule" && Number(posting.difference_percent) > 0) {
    return (
      <p className={styles.warning}>
        {comparison}. Não há tolerância de custo cadastrada para este produto, então o custo não trava: confira com a
        nota.
      </p>
    );
  }
  return <p className={styles.hint}>{comparison}.</p>;
}

function BatchLine({ item }: { item: InvoiceItem }) {
  const problem = item.posting ? BATCH_PROBLEMS[item.posting.batch_status] : undefined;
  if (!problem) return null;
  const total = item.batches.reduce((sum, batch) => sum + Number(batch.quantity), 0);
  return (
    <p className={styles.warning}>
      {problem}
      {item.posting?.batch_status === "mismatch" &&
        ` Lotes: ${quantityText(total)} ${item.unit}; item: ${quantityText(item.quantity)} ${item.unit}.`}
    </p>
  );
}
