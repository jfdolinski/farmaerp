import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { AnswerForm, AutoRefresh, TimeLeft } from "./ui";
import { amount, AnsweredTable, type RequestRow } from "./list";

export const metadata: Metadata = { title: "Pedidos de liberação · Suri" };


interface Requests {
  pending: RequestRow[];
  recent: RequestRow[];
}



export default function ReleaseRequestsPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando pedidos...</p>}>
        <Content />
      </Suspense>
    </main>
  );
}

async function Content() {
  const user = await requireUser("/liberacoes/pedidos");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando pedidos...</p>}>
      <Data user={user} />
    </Shell>
  );
}

async function Data({ user }: { user: CurrentUser }) {
  const result = await apiFetch<Requests>("/admin/release-requests");
  if (!result.ok) redirectIfNeeded(result.error, "/liberacoes/pedidos");
  const pending = result.ok ? result.data.pending : [];
  const recent = result.ok ? result.data.recent : [];

  return (
    <>
      <h1>Pedidos de liberação</h1>
      <AutoRefresh />
      <section className={styles.card}>
        <h2>Aguardando resposta</h2>
        <p className={styles.hint}>
          Pedidos que os caixas mandaram e que você pode liberar. Cada pedido vale por 5 minutos e a primeira resposta é a
          que conta. Esta tela se atualiza sozinha.
        </p>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && pending.length === 0 && <p className={styles.hint}>Nenhum pedido aguardando no momento.</p>}
        {pending.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Pedido</th>
                  <th>Quem pede</th>
                  <th>Valor</th>
                  <th>Responder</th>
                </tr>
              </thead>
              <tbody>
                {pending.map((row) => (
                  <tr key={row.id}>
                    <td>
                      <strong>{row.operation}</strong>
                      <br />
                      {row.description}
                      <br />
                      <TimeLeft expiresAt={row.expiresAt} />
                    </td>
                    <td>
                      {row.requesterName}
                      <br />
                      <small>
                        {row.terminalName} · {row.branchName}
                      </small>
                    </td>
                    <td>
                      {amount(row)}
                      {row.limitName && (
                        <>
                          <br />
                          <small>{row.limitName}</small>
                        </>
                      )}
                    </td>
                    <td>
                      <AnswerForm id={row.id} coversLimit={row.coversLimit} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>

      <section className={styles.card}>
        <h2>Últimos respondidos</h2>
        <p className={styles.hint}>
          Pedidos à distância respondidos nos últimos 7 dias.
          {can(user, "releases.view") && (
            <>
              {" "}
              As liberações feitas no balcão ficam em <Link href="/liberacoes">Liberações</Link>.
            </>
          )}
        </p>
        {result.ok && recent.length === 0 && <p className={styles.hint}>Nenhum pedido respondido.</p>}
        {recent.length > 0 && (
          <AnsweredTable rows={recent} userId={user.userId} />
        )}
      </section>
    </>
  );
}
