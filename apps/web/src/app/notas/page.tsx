import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser } from "@/lib/api";
import { AppHeader } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ARRIVAL_LABELS, CONFIRMATION_LABELS, dateText, moneyText, STATUS_LABELS } from "./format";
import { AwarenessList, SummaryRow, UploadForm } from "./ui";
import { CorrectionDaysForm } from "./correction-ui";
import { activeTab, TabItem, Tabs } from "../shell/tabs";

export const metadata: Metadata = { title: "Notas de compra · FarmaERP" };

interface InvoiceListRow {
  id: string;
  branch_name: string;
  supplier_name: string;
  series: number;
  number: string;
  issued_at: string;
  invoice_total: string;
  status: string;
  environment: number;
  item_count: string;
  pending_count: string;
  source: string;
  confirmation: string;
  confirmation_required: boolean;
  cancelled_at: string | null;
}

const STATUSES = ["review", "posted", "not_postable", "cancelled"];

interface CorrectionRow {
  id: string;
  invoice_id: string;
  number: string;
  series: number;
  supplier_name: string;
  branch_name: string;
  status: "open" | "requested" | "received" | "dismissed";
  requested_at: string | null;
  request_channel: "manual" | "email" | null;
  overdue: boolean;
  created_at: string;
  lines: number;
}

const CORRECTION_STATUS: Record<CorrectionRow["status"], string> = {
  open: "A pedir",
  requested: "Pedida",
  received: "Recebida: conferir",
  dismissed: "Dispensada",
};

type SearchParams = Promise<{ situacao?: string | string[]; aba?: string | string[] }>;

export default function InvoicesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando notas...</p>}>
        <InvoicesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function InvoicesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/notas");
  const canManage = can(user, "purchases.manage");

  if (!can(user, "purchases.view") && !canManage) {
    return (
      <>
        <AppHeader user={user} />
        <h1>Notas de compra</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de compra.</p>
        </section>
      </>
    );
  }

  const { situacao, aba } = await searchParams;
  const status = typeof situacao === "string" && STATUSES.includes(situacao) ? situacao : "";
  const listInvoices = () => apiFetch<InvoiceListRow[]>(`/admin/purchase-invoices?status=${status}`);
  // Os resumos aguardando ciência vêm sempre (dão o número da aba); a lista de notas, só na aba dela.
  const [requested, summaries, corrections] = await Promise.all([
    aba === "ciencia" || aba === "correcoes" ? null : listInvoices(),
    apiFetch<SummaryRow[]>("/admin/purchase-summaries"),
    // As pendências de carta de correção vêm sempre (dão o número e o destaque da aba).
    apiFetch<CorrectionRow[]>("/admin/purchase-corrections"),
  ]);
  const overdue = corrections.ok ? corrections.data.filter((row) => row.overdue).length : 0;
  const tabs: TabItem[] = [
    { id: "notas", label: "Notas" },
    ...(summaries.ok && summaries.data.length > 0
      ? [{ id: "ciencia", label: "Aguardando ciência", count: summaries.data.length, attention: true }]
      : []),
    {
      id: "correcoes",
      label: "Cartas de correção",
      count: corrections.ok ? corrections.data.length : undefined,
      attention: overdue > 0 || (corrections.ok && corrections.data.some((row) => row.status === "open" || row.status === "received")),
    },
  ];
  const tab = activeTab(tabs, aba);
  const invoices = tab === "notas" ? (requested ?? (await listInvoices())) : null;
  const setting = tab === "correcoes" ? await apiFetch<{ reminder_days: number; can_edit: boolean }>("/admin/purchase-correction-setting") : null;
  const main = invoices ?? (tab === "correcoes" ? corrections : summaries);
  if (!main.ok) redirectIfNeeded(main.error, "/notas");

  return (
    <>
      <AppHeader user={user} />
      <div className={styles.header}>
        <h1>Notas de compra</h1>
        <Link href="/fornecedores">Fornecedores</Link>
      </div>
      <Tabs base="/notas" items={tabs} active={tab} keep={status ? { situacao: status } : {}}>
        {!summaries.ok && <ErrorNotice error={summaries.error} />}
        {tab === "ciencia" && summaries.ok && (
          <section className={styles.card}>
            <h2>Aguardando ciência</h2>
            <AwarenessList rows={summaries.data} />
          </section>
        )}
        {tab === "correcoes" && (
          <>
            <section className={styles.card}>
              <h2>Cartas de correção a pedir aos fornecedores</h2>
              <p className={styles.hint}>
                Quando a entrada corrige o lote, a validade ou o registro no Ministério da Saúde de uma nota, só o fornecedor pode
                emitir a carta de correção. Cada nota abre o pedido pronto (texto e PDF).
              </p>
              {overdue > 0 && (
                <p className={styles.warning}>
                  {overdue} {overdue === 1 ? "pedido passou" : "pedidos passaram"} do prazo sem a carta: cobre o fornecedor.
                </p>
              )}
              {!corrections.ok && <ErrorNotice error={corrections.error} />}
              {corrections.ok && corrections.data.length === 0 && <p className={styles.hint}>Nenhuma carta de correção pendente.</p>}
              {corrections.ok && corrections.data.length > 0 && (
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Nota</th>
                        <th>Fornecedor</th>
                        <th>Filial</th>
                        <th>Correções</th>
                        <th>Situação</th>
                      </tr>
                    </thead>
                    <tbody>
                      {corrections.data.map((row) => (
                        <tr key={row.id}>
                          <td>
                            <Link href={`/notas/${row.invoice_id}?aba=correcao`}>
                              {row.number} / {row.series}
                            </Link>
                          </td>
                          <td>{row.supplier_name}</td>
                          <td>{row.branch_name}</td>
                          <td>{row.lines}</td>
                          <td>
                            {CORRECTION_STATUS[row.status]}
                            {row.requested_at && (
                              <small className={styles.hint}>
                                {" "}
                                em {dateText(row.requested_at)}
                                {row.request_channel === "email" ? " por e-mail" : ""}
                              </small>
                            )}
                            {row.overdue && <small className={styles.warning}> · passou do prazo</small>}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>
            {setting?.ok && (
              <section className={styles.card}>
                <h2>Prazo para cobrar</h2>
                {setting.data.can_edit ? (
                  <CorrectionDaysForm days={setting.data.reminder_days} />
                ) : (
                  <p className={styles.hint}>A carta é cobrada {setting.data.reminder_days} dias depois do pedido.</p>
                )}
              </section>
            )}
          </>
        )}
        {tab === "notas" && invoices && (
          <>
            {canManage && (
              <section className={styles.card}>
                <h2>Importar XML</h2>
                <UploadForm />
              </section>
            )}
            <section className={styles.card}>
              <form action="/notas" className={styles.inline}>
                <label>
                  Situação
                  <select name="situacao" defaultValue={status}>
                    <option value="">Todas</option>
                    <option value="review">Em conferência</option>
                    <option value="posted">Lançada no estoque</option>
                    <option value="not_postable">Não vai para o estoque</option>
                    <option value="cancelled">Cancelada</option>
                  </select>
                </label>
                <button type="submit">Filtrar</button>
              </form>
              {!invoices.ok && <ErrorNotice error={invoices.error} />}
              {invoices.ok && invoices.data.length === 0 && (
                <p className={styles.hint}>Nenhuma nota importada ainda.</p>
              )}
              {invoices.ok && invoices.data.length > 0 && (
                <div className={styles.tableWrap}>
                  <table>
                    <thead>
                      <tr>
                        <th>Nota</th>
                        <th>Fornecedor</th>
                        <th>Filial</th>
                        <th>Emissão</th>
                        <th>Valor</th>
                        <th>Situação</th>
                      </tr>
                    </thead>
                    <tbody>
                      {invoices.data.map((invoice) => (
                        <tr key={invoice.id}>
                          <td>
                            <Link href={`/notas/${invoice.id}`}>
                              {invoice.number} / {invoice.series}
                            </Link>
                            {invoice.environment === 2 && <small className={styles.warning}>Teste da Sefaz</small>}
                          </td>
                          <td>{invoice.supplier_name}</td>
                          <td>{invoice.branch_name}</td>
                          <td>{dateText(invoice.issued_at)}</td>
                          <td>{moneyText(invoice.invoice_total)}</td>
                          <td>
                            {STATUS_LABELS[invoice.status] ?? invoice.status}
                            {invoice.status === "review" && Number(invoice.pending_count) > 0 && (
                              <small className={styles.warning}>
                                {invoice.pending_count} de {invoice.item_count} itens a conferir
                              </small>
                            )}
                            {invoice.status === "review" && Number(invoice.pending_count) === 0 && (
                              <small>Todos os itens ligados</small>
                            )}
                            {invoice.cancelled_at && invoice.status === "posted" && (
                              <small className={styles.warning}>Cancelada pelo emitente depois do lançamento</small>
                            )}
                            {invoice.status !== "cancelled" && (
                              <small className={invoice.confirmation === "confirmed" ? undefined : styles.hint}>
                                {CONFIRMATION_LABELS[invoice.confirmation] ?? invoice.confirmation}
                                {invoice.source !== "manual" && ` · por ${ARRIVAL_LABELS[invoice.source] ?? invoice.source}`}
                              </small>
                            )}
                          </td>
                        </tr>
                      ))}
                    </tbody>
                  </table>
                </div>
              )}
            </section>
          </>
        )}
      </Tabs>
    </>
  );
}
