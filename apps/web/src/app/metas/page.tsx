import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { NewTargetForm } from "./ui";
import { type Target, TargetTable } from "./list";

export const metadata: Metadata = { title: "Metas · Suri" };


interface Targets {
  month: string;
  days: number;
  elapsed: number;
  branches: { branch_id: string; name: string; can_manage: boolean }[];
  sellers: { branch_id: string; seller_id: string; name: string }[];
  targets: Target[];
}

type SearchParams = Promise<{ mes?: string; filial?: string }>;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const MONTH = /^\d{4}-(0[1-9]|1[0-2])$/;

export default function TargetsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando metas...</p>}>
        <TargetsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function TargetsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/metas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando metas...</p>}>
      <TargetsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function TargetsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const params = await searchParams;
  const today = new Intl.DateTimeFormat("en-CA", { timeZone: "America/Sao_Paulo" }).format(new Date());
  const month = typeof params.mes === "string" && MONTH.test(params.mes) ? params.mes : today.slice(0, 7);
  const branch = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const query = new URLSearchParams({ month, ...(branch ? { branch } : {}) });
  const result = await apiFetch<Targets>(`/admin/sales-targets?${query.toString()}`);
  if (!result.ok) redirectIfNeeded(result.error, "/metas");
  const data = result.ok ? result.data : null;
  const manageable = data ? data.branches.filter((item) => item.can_manage) : [];
  const manufacturers = manageable.length > 0 ? await apiFetch<string[]>("/admin/sales-targets/manufacturers") : null;
  const current = month === today.slice(0, 7);

  return (
    <>
      <h1>Metas</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Metas do mês por quantidade, produto e fabricante, da filial ou de cada vendedor. O atingido é calculado na
          hora pelas vendas do mês, já descontadas as devoluções e as vendas canceladas.
          {can(user, "goals.manage") && (
            <>
              {" "}
              Faturamento, ticket médio e os outros indicadores ficam em <Link href="/cadastro-de-metas">Cadastro de metas</Link>.
            </>
          )}
        </p>
        <form action="/metas" className={styles.inline}>
          <label>
            Mês
            <input type="month" name="mes" defaultValue={month} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(data?.branches ?? []).map((item) => (
                <option key={item.branch_id} value={item.branch_id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {data && data.targets.length === 0 && (
          <p className={styles.hint}>
            Nenhuma meta neste mês{manageable.length === 0 ? " para você" : ""}.
          </p>
        )}
        {data && data.targets.length > 0 && (
          <TargetTable rows={data.targets} current={current} userId={user.userId} resetKey={month} />
        )}
      </section>

      {data && manageable.length > 0 && (
        <section className={styles.card}>
          <h2>Lançar meta de {month.slice(5)}/{month.slice(0, 4)}</h2>
          <NewTargetForm
            month={month}
            branches={manageable}
            sellers={data.sellers}
            manufacturers={manufacturers?.ok ? manufacturers.data : []}
          />
        </section>
      )}
    </>
  );
}
