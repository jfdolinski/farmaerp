import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import {
  currentMonth,
  moneyText,
} from "./format";
import { ServiceInvoiceTable, type ServiceInvoiceRow } from "./list";

export const metadata: Metadata = { title: "Notas de serviço · Suri" };

type SearchParams = Promise<{ de?: string; ate?: string; situacao?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

export default function ServiceInvoicesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando notas de serviço...</p>}>
        <ServiceInvoicesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ServiceInvoicesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/notas-servico");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando notas de serviço...</p>}>
      <ServiceInvoicesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ServiceInvoicesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "purchases.view") && !can(user, "purchases.manage")) {
    return (
      <>
        <h1>Notas de serviço</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de serviço.</p>
        </section>
      </>
    );
  }

  const params = await searchParams;
  const month = currentMonth();
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : month.from;
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : month.to;
  const status = ["active", "cancelled", "replaced"].includes(params.situacao ?? "") ? (params.situacao as string) : "";
  const query = new URLSearchParams({ from, to, ...(status ? { status } : {}) });
  const result = await apiFetch<ServiceInvoiceRow[]>(`/admin/service-invoices?${query.toString()}`);
  if (!result.ok) redirectIfNeeded(result.error, "/notas-servico");
  const rows = result.ok ? result.data : [];
  const valid = rows.filter((row) => row.status === "active");
  const sum = (field: "service_value" | "total_withheld" | "net_value") =>
    valid.reduce((total, row) => total + Number(row[field]), 0);

  return (
    <>
      <div className={styles.header}>
        <h1>Notas de serviço</h1>
        <Link href="/notas">Entrada de mercadoria</Link>
      </div>
      <section className={styles.card}>
        <p className={styles.hint}>
          Notas de serviço em que a filial é a tomadora, baixadas do Ambiente Nacional da NFS-e pelo download automático
          ligado em Fiscal. Elas não mexem no estoque: ficam registradas para o contas a pagar e para o contador.
        </p>
        <form action="/notas-servico" className={styles.inline}>
          <label>
            Competência de
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={status}>
              <option value="">Todas</option>
              <option value="active">Válida</option>
              <option value="cancelled">Cancelada pelo prestador</option>
              <option value="replaced">Substituída</option>
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma nota de serviço neste período.</p>}
        {rows.length > 0 && (
          <>
            <ServiceInvoiceTable rows={rows} userId={user.userId} resetKey={query.toString()} />
            <p>
              Notas válidas no período: {valid.length.toLocaleString("pt-BR")} · Serviços {moneyText(sum("service_value"))}{" "}
              · Retenções {moneyText(sum("total_withheld"))} · Líquido {moneyText(sum("net_value"))}
            </p>
            {rows.length >= 200 && (
              <p className={styles.warning}>A lista mostra as 200 notas mais recentes. Diminua o período para ver todas.</p>
            )}
          </>
        )}
      </section>
    </>
  );
}
