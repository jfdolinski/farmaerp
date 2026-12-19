import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { getError } from "@farmaerp/error-catalog";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ConflictTable, type ConflictRow } from "./list";

export const metadata: Metadata = { title: "Sincronização · Suri" };


const KINDS: Record<string, string> = {
  log: "Registro de aviso ou erro do PDV",
  sale: "Venda",
  sale_return: "Devolução",
  quote: "Orçamento",
  cash_session_open: "Abertura de turno",
  cash_movement: "Sangria ou suprimento",
  cash_session_close: "Fechamento de turno",
  auth_event: "Entrada no PDV",
  face_enrollment: "Cadastro do rosto",
  table_layout: "Colunas das consultas",
  purchase_request: "Anotação de compra ou encomenda",
};
const STATUS = { abertos: "open", resolvidos: "resolved", todos: "all" } as const;
type StatusKey = keyof typeof STATUS;
type SearchParams = Promise<{ situacao?: string }>;


export default function SyncPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a sincronização...</p>}>
        <SyncContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SyncContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/sincronizacao");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a sincronização...</p>}>
      <SyncData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function SyncData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sync.view")) {
    return (
      <>
        <h1>Sincronização</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os conflitos de sincronização.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const statusKey: StatusKey = params.situacao && params.situacao in STATUS ? (params.situacao as StatusKey) : "abertos";
  const result = await apiFetch<ConflictRow[]>(`/admin/sync/conflicts?status=${STATUS[statusKey]}`);
  if (!result.ok) redirectIfNeeded(result.error, "/sincronizacao");

  return (
    <>
      <h1>Sincronização</h1>
      <section className={styles.card}>
        <h2>Conflitos</h2>
        <p className={styles.hint}>
          O que os terminais enviaram e a central não pôde aceitar. Nada se perde: o registro fica aqui como chegou, e o
          terminal segue enviando o resto. Se o motivo já foi corrigido (por exemplo, a API foi atualizada), use Reaplicar: a central tenta de novo com o
          mesmo conteúdo. Se não for o caso, marque como resolvido explicando o que foi feito. A
          situação de cada terminal fica em <Link href="/terminais">Terminais</Link>.
        </p>
        <nav className={styles.inline} aria-label="Situação">
          {(Object.keys(STATUS) as StatusKey[]).map((key) =>
            key === statusKey ? (
              <strong key={key}>{key[0].toUpperCase() + key.slice(1)}</strong>
            ) : (
              <Link key={key} href={`/sincronizacao?situacao=${key}`}>
                {key[0].toUpperCase() + key.slice(1)}
              </Link>
            ),
          )}
        </nav>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && result.data.length === 0 && (
          <p className={styles.hint}>
            {statusKey === "abertos" ? "Nenhum conflito aberto. Está tudo sincronizado." : "Nenhum conflito nesta lista."}
          </p>
        )}
        {result.ok && result.data.length > 0 && (
          <ConflictTable
            rows={result.data.map((row) => {
              const reason = getError(row.error_code);
              return {
                ...row,
                kind_text: KINDS[row.kind] ?? `Tipo "${row.kind}"`,
                reason_message: reason.message,
                reason_action: reason.action,
                retry_message: row.last_retry_code ? getError(row.last_retry_code).message : null,
              };
            })}
            userId={user.userId}
            resetKey={statusKey}
          />
        )}
        {result.ok && result.data.length >= 200 && (
          <p className={styles.warning}>A lista mostra os 200 conflitos mais recentes.</p>
        )}
      </section>
    </>
  );
}
