import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { FiscalNoteTable, STATUS_LABELS, type FiscalRow } from "./list";
import { ResendBatchProvider } from "./resend-panel";

export const metadata: Metadata = { title: "Notas fiscais · Suri" };



type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; situacao?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const dayText = (date: Date) => date.toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
const daysAgo = (days: number) => dayText(new Date(Date.now() - days * 86_400_000));

export default function FiscalDocumentsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando notas fiscais...</p>}>
        <FiscalContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function FiscalContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/notas-fiscais");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando notas fiscais...</p>}>
      <FiscalData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function FiscalData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Notas fiscais</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as vendas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : daysAgo(7);
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : daysAgo(0);
  const branch = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const status = typeof params.situacao === "string" && params.situacao in STATUS_LABELS ? params.situacao : "";
  const query = new URLSearchParams({ from, to, ...(branch ? { branch } : {}), ...(status ? { status } : {}) });
  const [documents, alerts, branches] = await Promise.all([
    apiFetch<FiscalRow[]>(`/admin/fiscal-documents?${query.toString()}`),
    apiFetch<FiscalRow[]>("/admin/fiscal-documents?alerts=1"),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!documents.ok) redirectIfNeeded(documents.error, "/notas-fiscais");
  const canCancel = can(user, "fiscal.cancel");
  const canVoid = can(user, "fiscal.void");

  return (
    <ResendBatchProvider>
      <h1>Notas fiscais</h1>
      <p className={styles.hint}>
        NFC-e e NF-e de venda emitidas nos caixas. A central consulta a Sefaz e, de hora em hora, reenvia até 30 notas que ficaram paradas
        (em contingência ou pendentes) há mais da metade do prazo; a recusada vira aviso. O cancelamento desfaz a venda
        junto e vale até 30 minutos depois da autorização na NFC-e e até 24 horas na NF-e de venda (modelo 55).{" "}
        {canVoid && <Link href="/notas-fiscais/inutilizacao">Inutilizar numeração</Link>}
      </p>
      <p className={styles.hint}>
        Reenviar à Sefaz manda de novo o mesmo XML que o caixa assinou: serve para a nota que ficou parada. A recusada
        costuma precisar ser refeita: corrija o motivo e peça ao caixa em <Link href="/vendas">Vendas</Link>.
      </p>

      {alerts.ok && alerts.data.length > 0 && (
        <section className={styles.card}>
          <h2>Avisos</h2>
          <p className={styles.hint}>
            Notas que a central não conseguiu resolver sozinha. Confira o motivo, corrija (por exemplo, o cadastro do produto
            ou o certificado) e reenvie; ou marque como visto.
          </p>
          <FiscalNoteTable rows={alerts.data} userId={user.userId} resetKey="alertas" canCancel={canCancel} />
        </section>
      )}

      <section className={styles.card}>
        <form action="/notas-fiscais" className={styles.inline}>
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(branches.ok ? branches.data : []).map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={status}>
              <option value="">Todas</option>
              {Object.entries(STATUS_LABELS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!documents.ok && <ErrorNotice error={documents.error} />}
        {documents.ok && documents.data.length === 0 && <p className={styles.hint}>Nenhuma nota no período.</p>}
        {documents.ok && documents.data.length > 0 && <FiscalNoteTable rows={documents.data} userId={user.userId} resetKey={query.toString()} canCancel={canCancel} />}
        {documents.ok && documents.data.length >= 500 && (
          <p className={styles.warning}>A lista mostra as 500 notas mais recentes. Diminua o período para ver todas.</p>
        )}
      </section>
    </ResendBatchProvider>
  );
}
