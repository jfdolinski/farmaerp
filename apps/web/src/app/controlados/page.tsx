import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { DispensingTable, type DispensingRow } from "./list";

export const metadata: Metadata = { title: "Controlados · Suri" };

const STATUS = { todas: "all", pendentes: "pending", completas: "complete" } as const;
type StatusKey = keyof typeof STATUS;
type SearchParams = Promise<{ situacao?: string; de?: string; ate?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

export default function ControlledPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando controlados...</p>}>
        <ControlledContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ControlledContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/controlados");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando controlados...</p>}>
      <ControlledData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ControlledData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "controlled.view")) {
    return (
      <>
        <h1>Controlados</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as vendas de controlados.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const statusKey: StatusKey = params.situacao && params.situacao in STATUS ? (params.situacao as StatusKey) : "todas";
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : "";
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : "";
  const query = new URLSearchParams({ status: STATUS[statusKey], ...(from ? { from } : {}), ...(to ? { to } : {}) });
  const result = await apiFetch<DispensingRow[]>(`/admin/controlled?${query.toString()}`);
  if (!result.ok) redirectIfNeeded(result.error, "/controlados");
  const pending = result.ok ? result.data.filter((row) => row.status === "pending").length : 0;

  return (
    <>
      <h1>Controlados</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Vendas de controlados feitas nos PDVs, com a receita, o comprador, o lote e o farmacêutico que liberou. As
          pendentes foram liberadas com o estoque negativo e ficam sem os dados do SNGPC até a tela de manutenção (Etapa
          8). O documento do comprador aparece mascarado.
        </p>
        <nav className={styles.inline} aria-label="Situação">
          {(Object.keys(STATUS) as StatusKey[]).map((key) =>
            key === statusKey ? (
              <strong key={key}>{key[0].toUpperCase() + key.slice(1)}</strong>
            ) : (
              <Link key={key} href={`/controlados?situacao=${key}`}>
                {key[0].toUpperCase() + key.slice(1)}
              </Link>
            ),
          )}
        </nav>
        <form action="/controlados" className={styles.inline}>
          <input type="hidden" name="situacao" value={statusKey} />
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && pending > 0 && statusKey !== "completas" && (
          <p className={styles.warning}>
            {pending === 1 ? "1 venda pendente" : `${pending} vendas pendentes`} de dados para o SNGPC.
          </p>
        )}
        {result.ok && result.data.length === 0 && <p className={styles.hint}>Nenhuma venda de controlado no período.</p>}
        {result.ok && result.data.length > 0 && <DispensingTable rows={result.data} userId={user.userId} resetKey={query.toString()} />}
      </section>
    </>
  );
}
