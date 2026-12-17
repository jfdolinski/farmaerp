import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { cnpjText } from "../../fornecedores/format";
import styles from "../../terminais/page.module.css";
import { dateTimeText, dayText, keyText, moneyText, quantityText, STATUS_LABELS } from "../../notas/format";
import { kindLabel } from "../../produtos/kinds";
import { type Payable, PayableSection } from "../../notas/payable";
import {
  type AuditEntry,
  AuditSection,
  BatchesSection,
  type Installment,
  InstallmentsSection,
  itemContent,
  ItemTaxes,
  NoteDataSection,
} from "../../notas/[id]/xml-sections";
import { activeTab, type TabItem, Tabs } from "../../shell/tabs";
import { DeleteEntry } from "../delete-entry";
import { ItemsEditor, type MaintenanceItem } from "../items-editor";

export const metadata: Metadata = { title: "Manutenção de nota · Suri" };

interface InvoiceEvent {
  kind: "posted" | "reversed" | "cancelled";
  reason: string | null;
  created_at: string;
  user_name: string | null;
}

/** O que a manutenção usa do detalhe da nota (o mesmo de /notas/[id]). */
interface InvoiceDetail {
  id: string;
  branch_name: string;
  supplier_id: string;
  supplier_name: string;
  emitter_cnpj: string;
  access_key: string;
  series: number;
  number: string;
  issued_at: string;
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
  can_post: boolean;
  can_negative_stock: boolean;
  can_delete: boolean;
  cancelled_at: string | null;
  returns: { returns: unknown[] };
  items: (MaintenanceItem & {
    batches: { number: string; quantity: number; manufacturedOn: string | null; expiresOn: string; barcode: string | null }[];
  })[];
  events: InvoiceEvent[];
  content: Record<string, unknown> | null;
  installments: Installment[];
  audit: AuditEntry[];
}

const EVENT_LABELS: Record<InvoiceEvent["kind"], string> = {
  posted: "Lançada",
  reversed: "Estornada",
  cancelled: "Cancelada",
};

type Params = Promise<{ id: string }>;
type SearchParams = Promise<{ aba?: string | string[] }>;

export default function MaintenanceInvoicePage({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando nota...</p>}>
        <MaintenanceInvoiceContent params={params} searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function MaintenanceInvoiceContent({ params, searchParams }: { params: Params; searchParams: SearchParams }) {
  const { id } = await params;
  const user = await requireUser(`/manutencao-notas/${id}`);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando nota...</p>}>
      <MaintenanceInvoiceData params={params} searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function MaintenanceInvoiceData({
  params,
  searchParams,
  user,
}: {
  params: Params;
  searchParams: SearchParams;
  user: CurrentUser;
}) {
  const { id } = await params;
  const path = `/manutencao-notas/${id}`;
  if (!can(user, "purchases.view") && !can(user, "purchases.manage")) {
    return (
      <>
        <h1>Manutenção de nota</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de compra.</p>
        </section>
      </>
    );
  }

  const [result, payableResult] = await Promise.all([
    apiFetch<InvoiceDetail>(`/admin/purchase-invoices/${encodeURIComponent(id)}`),
    apiFetch<Payable>(`/admin/purchase-invoices/${encodeURIComponent(id)}/payable`),
  ]);
  if (!result.ok) {
    redirectIfNeeded(result.error, path);
    return (
      <>
        <h1>Manutenção de nota</h1>
        <ErrorNotice error={result.error} />
        <Link href="/manutencao-notas">Voltar para a manutenção de notas</Link>
      </>
    );
  }
  const invoice = result.data;
  const header = (
    <div className={styles.header}>
      <h1>
        Nota {invoice.number} / {invoice.series}
      </h1>
      <Link href="/manutencao-notas">Voltar para a manutenção de notas</Link>
    </div>
  );
  if (invoice.status !== "posted") {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>
            Esta nota não está lançada ({STATUS_LABELS[invoice.status] ?? invoice.status}). A manutenção é só para notas
            lançadas.
          </p>
          <Link href={`/notas/${invoice.id}`}>Abrir a nota na entrada de mercadoria</Link>
        </section>
      </>
    );
  }

  const batchRows = invoice.items.flatMap((item) =>
    item.batches.map((batch) => ({ itemNumber: item.item_number, description: item.description, unit: item.unit, ...batch })),
  );
  const tabs: TabItem[] = [
    { id: "resumo", label: "Resumo" },
    { id: "itens", label: "Itens", count: invoice.items.length },
    { id: "dados", label: "Dados da nota" },
    { id: "pagar", label: "Contas a pagar" },
    { id: "lotes", label: "Lotes", count: batchRows.length || undefined },
    { id: "auditoria", label: "Auditoria" },
  ];
  const tab = activeTab(tabs, (await searchParams).aba);
  const totals: [string, string][] = [
    ["Produtos", invoice.products_total],
    ["Desconto", invoice.discount_total],
    ["Frete", invoice.freight_total],
    ["Seguro", invoice.insurance_total],
    ["Outras despesas", invoice.other_total],
    ["IPI", invoice.ipi_total],
    ["ICMS ST", invoice.st_total],
  ];
  const hasReturn = invoice.returns.returns.length > 0;

  return (
    <>
      {header}
      <Tabs base={path} items={tabs} active={tab}>
        {tab === "resumo" && (
          <section className={styles.card}>
            <h2>{invoice.supplier_name}</h2>
            <p className={styles.hint}>
              <Link href={`/fornecedores/${invoice.supplier_id}`}>CNPJ {cnpjText(invoice.emitter_cnpj)}</Link> · Para{" "}
              {invoice.branch_name} · Emitida em {dateTimeText(invoice.issued_at)} · Protocolo {invoice.protocol_number}
            </p>
            <p className={styles.hint}>Chave {keyText(invoice.access_key)}</p>
            {invoice.environment === 2 && (
              <p className={styles.warning} role="status">
                Nota do ambiente de teste da Sefaz. Só a homologação aceita notas assim.
              </p>
            )}
            <p>
              <strong>{STATUS_LABELS[invoice.status] ?? invoice.status}</strong>
              {hasReturn && " · Com devolução ao fornecedor"}
            </p>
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
            {invoice.cancelled_at && (
              <p className={styles.warning} role="alert">
                O emitente cancelou esta nota em {dateTimeText(invoice.cancelled_at)}, depois do lançamento. Confira com o
                fornecedor na entrada de mercadoria.
              </p>
            )}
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
        )}

        {tab === "itens" && (
          <ItemsEditor
            invoiceId={invoice.id}
            items={invoice.items}
            canEdit={invoice.can_post}
            canNegative={invoice.can_negative_stock}
            details={Object.fromEntries(
              invoice.items.map((item) => [
                item.id,
                <>
                  {item.product_kind && item.product_kind !== "resale" && (
                    <small className={styles.warning}>
                      {kindLabel(item.product_kind)}
                      {item.product_kind === "internal_use" || item.product_kind === "gift"
                        ? ": entra com custo, sem somar estoque"
                        : ""}
                    </small>
                  )}
                  {item.batches.length > 0 && (
                    <small className={styles.hint}>
                      Lotes:{" "}
                      {item.batches
                        .map((batch) => `${batch.number} (${quantityText(batch.quantity)}, validade ${dayText(batch.expiresOn)})`)
                        .join(", ")}
                    </small>
                  )}
                  <ItemTaxes det={itemContent(invoice.content, item.item_number)} />
                </>,
              ]),
            )}
            lockedReason={
              hasReturn
                ? "Esta nota tem devolução ao fornecedor: o fracionamento não pode mais ser alterado e a entrada não pode ser excluída."
                : null
            }
            sideAction={
              invoice.can_delete && (
                <DeleteEntry
                  invoiceId={invoice.id}
                  label={`nota ${invoice.number} / ${invoice.series}`}
                  blockedReason={hasReturn ? "Esta nota tem devolução ao fornecedor: a entrada não pode ser excluída." : null}
                />
              )
            }
          />
        )}

        {tab === "dados" && (
          <>
            {invoice.content ? (
              <NoteDataSection content={invoice.content} />
            ) : (
              <section className={styles.card}>
                <p className={styles.hint}>O XML desta nota ainda não foi lido.</p>
              </section>
            )}
            <InstallmentsSection installments={invoice.installments} read={invoice.content !== null} />
          </>
        )}

        {tab === "pagar" && payableResult.ok && payableResult.data.confirmed && (
          // Só consulta: sem confirmar nem ajustar títulos (isso fica no contas a pagar).
          <PayableSection invoiceId={invoice.id} payable={{ ...payableResult.data, can_confirm: false }} checkedIn />
        )}
        {tab === "pagar" && payableResult.ok && !payableResult.data.confirmed && (
          <section className={styles.card}>
            <h2>Contas a pagar</h2>
            <p className={styles.hint}>Esta nota foi lançada sem a confirmação do contas a pagar na entrada.</p>
          </section>
        )}
        {tab === "pagar" && !payableResult.ok && <ErrorNotice error={payableResult.error} />}

        {tab === "lotes" && <BatchesSection rows={batchRows} />}

        {tab === "auditoria" && <AuditSection audit={invoice.audit} />}
      </Tabs>
    </>
  );
}
