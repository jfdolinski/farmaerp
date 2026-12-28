import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { AwarenessList, SummaryRow, UploadForm } from "./ui";
import { type InvoiceVolumes, volumesComparison, volumesDiffer } from "./checkin-group";
import { EntryPanel, type Panel } from "./entry-panel";
import { dateText, dateTimeText, moneyText } from "./format";
import { cnpjText } from "../fornecedores/format";
import { CorrectionDaysForm } from "./correction-ui";
import { KeyRequestPanel, type KeyRequestRow } from "./key-request";
import { activeTab, TabItem, Tabs } from "../shell/tabs";

export const metadata: Metadata = { title: "Entrada de mercadoria · Suri" };

interface CorrectionRow {
  id: string;
  invoice_id: string;
  number: string;
  series: number;
  supplier_name: string;
  branch_name: string;
  status: "open" | "requested" | "received" | "dismissed";
  requested_at: string | null;
  request_channel: "manual" | "email" | "whatsapp" | null;
  overdue: boolean;
  created_at: string;
  lines: number;
}

/** Entrega recebida na loja pelo Suri Equipe: quem recebeu, quando, os volumes e as notas. */
interface ReceiptRow {
  id: string;
  branchName: string;
  receivedAt: string;
  receivedByName: string;
  volumes: number;
  /** Volumes que as notas da entrega informam no frete do XML. */
  invoiceVolumes?: InvoiceVolumes;
  invoices: {
    accessKey: string;
    number: number;
    series: number;
    emitterCnpj: string;
    supplierName: string | null;
    invoiceId: string | null;
    total: number | null;
    volumes?: number | null;
  }[];
}

const CORRECTION_STATUS: Record<CorrectionRow["status"], string> = {
  open: "A pedir",
  requested: "Pedida",
  received: "Recebida: conferir",
  dismissed: "Dispensada",
};

type SearchParams = Promise<{ aba?: string | string[] }>;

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
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando notas...</p>}>
      <InvoicesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function InvoicesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "purchases.manage");

  if (!can(user, "purchases.view") && !canManage) {
    return (
      <>
        <h1>Entrada de mercadoria</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de compra.</p>
        </section>
      </>
    );
  }

  const { aba } = await searchParams;
  const loadPanel = () => apiFetch<Panel>("/admin/purchase-entry-panel");
  // Os resumos aguardando ciência vêm sempre (dão o número da aba); o painel, só na aba dele.
  const [requested, summaries, corrections] = await Promise.all([
    aba === "ciencia" || aba === "correcoes" ? null : loadPanel(),
    apiFetch<SummaryRow[]>("/admin/purchase-summaries"),
    // As pendências de carta de correção vêm sempre (dão o número e o destaque da aba).
    apiFetch<CorrectionRow[]>("/admin/purchase-corrections"),
  ]);
  const overdue = corrections.ok ? corrections.data.filter((row) => row.overdue).length : 0;
  const waiting = summaries.ok ? summaries.data.filter((row) => !row.dismissed).length : 0;
  const tabs: TabItem[] = [
    { id: "notas", label: "Entrada" },
    ...(summaries.ok && summaries.data.length > 0
      ? [{ id: "ciencia", label: "Aguardando ciência", count: waiting, attention: waiting > 0 }]
      : []),
    {
      id: "correcoes",
      label: "Cartas de correção",
      count: corrections.ok ? corrections.data.length : undefined,
      attention: overdue > 0 || (corrections.ok && corrections.data.some((row) => row.status === "open" || row.status === "received")),
    },
  ];
  tabs.push({ id: "recebimentos", label: "Recebidas na loja" });
  const tab = activeTab(tabs, aba);
  const receipts = tab === "recebimentos" ? await apiFetch<ReceiptRow[]>("/admin/goods-receipts") : null;
  const panel = tab === "notas" ? (requested ?? (await loadPanel())) : null;
  const setting = tab === "correcoes" ? await apiFetch<{ reminder_days: number; can_edit: boolean }>("/admin/purchase-correction-setting") : null;
  // Busca pela chave: só na aba de entrada e para quem cuida das compras.
  const [branches, keyRequests] =
    tab === "notas" && canManage
      ? await Promise.all([
          apiFetch<{ id: string; name: string }[]>("/admin/branches"),
          apiFetch<KeyRequestRow[]>("/admin/purchase-key-requests"),
        ])
      : [null, null];
  const main = panel ?? receipts ?? (tab === "correcoes" ? corrections : summaries);
  if (!main.ok) redirectIfNeeded(main.error, "/notas");

  return (
    <>
      <div className={styles.header}>
        <h1>Entrada de mercadoria</h1>
        <Link href="/fornecedores">Fornecedores</Link>
      </div>
      <Tabs base="/notas" items={tabs} active={tab}>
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
                                {row.request_channel === "email" ? " por e-mail" : row.request_channel === "whatsapp" ? " pelo WhatsApp" : ""}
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
        {tab === "recebimentos" && receipts && (
          <section className={styles.card}>
            <h2>Notas recebidas na loja</h2>
            <p className={styles.hint}>
              Quando a mercadoria chega, o recebedor lê no Suri Equipe o código de barras de cada nota e informa os volumes. Aqui
              fica quem recebeu, quando e o que veio em cada entrega, com os volumes que as notas informam no frete para comparar. A nota que o sistema ainda não tinha é buscada na Sefaz
              sozinha.
            </p>
            {!receipts.ok && <ErrorNotice error={receipts.error} />}
            {receipts.ok && receipts.data.length === 0 && <p className={styles.hint}>Nenhum recebimento registrado.</p>}
            {receipts.ok && receipts.data.length > 0 && (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Recebida em</th>
                      <th>Filial</th>
                      <th>Recebedor</th>
                      <th>Volumes</th>
                      <th>Notas</th>
                    </tr>
                  </thead>
                  <tbody>
                    {receipts.data.map((row) => (
                      <tr key={row.id}>
                        <td>{dateTimeText(row.receivedAt)}</td>
                        <td>{row.branchName}</td>
                        <td>{row.receivedByName}</td>
                        <td>
                          {row.volumes}
                          {volumesComparison(row.volumes, row.invoiceVolumes) && (
                            <small className={volumesDiffer(row.volumes, row.invoiceVolumes) ? styles.warning : undefined}>
                              {volumesComparison(row.volumes, row.invoiceVolumes)}
                            </small>
                          )}
                        </td>
                        <td>
                          {row.invoices.map((invoice) => (
                            <div key={invoice.accessKey}>
                              {invoice.invoiceId ? (
                                <Link href={`/notas/${invoice.invoiceId}`}>
                                  {invoice.number} / {invoice.series}
                                </Link>
                              ) : (
                                <>
                                  {invoice.number} / {invoice.series}
                                </>
                              )}{" "}
                              · {invoice.supplierName ?? `CNPJ ${cnpjText(invoice.emitterCnpj)}`}
                              {invoice.total !== null && ` · ${moneyText(invoice.total)}`}
                              {invoice.volumes != null && ` · ${invoice.volumes} ${invoice.volumes === 1 ? "volume" : "volumes"}`}
                              {!invoice.invoiceId && <small className={styles.warning}> · aguardando o XML</small>}
                            </div>
                          ))}
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        )}
        {tab === "notas" && panel && (
          <>
            {!panel.ok && <ErrorNotice error={panel.error} />}
            {panel.ok && <EntryPanel panel={panel.data} userId={user.userId} canManage={canManage} />}
            {canManage && branches?.ok && keyRequests?.ok && (
              <details className={styles.card} open={keyRequests.data.some((row) => row.status === "pending")}>
                <summary>
                  Buscar nota pela chave de acesso
                  {keyRequests.data.some((row) => row.status === "pending") && (
                    <small className={styles.hint}> · {keyRequests.data.filter((row) => row.status === "pending").length} em andamento</small>
                  )}
                </summary>
                <KeyRequestPanel branches={branches.data} rows={keyRequests.data} />
              </details>
            )}
            {keyRequests && !keyRequests.ok && <ErrorNotice error={keyRequests.error} />}
            {canManage && (
              <details className={styles.card}>
                <summary>Importar XML manualmente</summary>
                <p className={styles.hint}>
                  As notas chegam sozinhas pelo download da Sefaz e pelo e-mail da filial. Se não chegou, busque pela chave; use isto só para um XML que nem assim chegou.
                </p>
                <UploadForm />
              </details>
            )}
          </>
        )}
      </Tabs>
    </>
  );
}
