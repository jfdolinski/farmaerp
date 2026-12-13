import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { NewTargetForm, RemoveTargetButton } from "./ui";

export const metadata: Metadata = { title: "Metas · Suri" };

interface Target {
  id: string;
  branch_id: string;
  branch_name: string;
  seller_id: string | null;
  seller_name: string | null;
  kind: "quantity" | "product" | "manufacturer" | "coupons";
  measure: "quantity" | "revenue";
  product_code: number | null;
  product_name: string | null;
  manufacturer: string | null;
  amount: number;
  achieved: number;
  pct: number;
  projection: number | null;
  per_day_left: number | null;
  can_manage: boolean;
}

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

const units = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 3 });
const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const amountText = (target: Target, value: number) =>
  target.measure === "revenue" ? money(value) : target.kind === "coupons" ? `${units(value)} cupons` : `${units(value)} un.`;

function subject(target: Target): string {
  if (target.kind === "product") return `${target.product_code ?? ""} · ${target.product_name ?? "Produto"}`;
  if (target.kind === "manufacturer") return `Fabricante ${target.manufacturer ?? ""}`;
  return target.kind === "coupons" ? "Todas as vendas" : "Todas as unidades";
}
const kindText = (target: Target) =>
  target.kind === "coupons" ? "Cupons" : target.kind === "quantity" ? "Quantidade" : target.kind === "product" ? "Produto" : target.measure === "revenue" ? "Fabricante (faturamento)" : "Fabricante (unidades)";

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
          {can(user, "sales.view") && (
            <>
              {" "}
              A meta de faturamento geral fica no <Link href="/?aba=metas">Painel</Link>.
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
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Filial</th>
                  <th>Para quem</th>
                  <th>Tipo</th>
                  <th>Alvo</th>
                  <th>Meta</th>
                  <th>Atingido</th>
                  <th>%</th>
                  {current && <th>Falta por dia</th>}
                  {current && <th>Projeção do mês</th>}
                  <th />
                </tr>
              </thead>
              <tbody>
                {data.targets.map((target) => (
                  <tr key={target.id}>
                    <td>{target.branch_name}</td>
                    <td>{target.seller_name ?? "A filial toda"}</td>
                    <td>{kindText(target)}</td>
                    <td>{subject(target)}</td>
                    <td>{amountText(target, target.amount)}</td>
                    <td>{amountText(target, target.achieved)}</td>
                    <td>
                      <span className={target.pct >= 100 ? styles.success : undefined}>
                        {target.pct.toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%
                      </span>
                      <br />
                      <progress value={Math.max(0, Math.min(100, target.pct))} max={100} aria-label={`Atingido de ${subject(target)}`} />
                    </td>
                    {current && <td>{target.per_day_left === null ? "—" : amountText(target, target.per_day_left)}</td>}
                    {current && (
                      <td>
                        {target.projection === null ? "—" : amountText(target, target.projection)}
                        {target.projection !== null && (
                          <small className={target.projection >= target.amount ? undefined : styles.warning}>
                            {target.projection >= target.amount ? " bate a meta" : " abaixo da meta"}
                          </small>
                        )}
                      </td>
                    )}
                    <td>
                      {target.can_manage && (
                        <RemoveTargetButton id={target.id} label={`${subject(target)} (${target.seller_name ?? target.branch_name})`} />
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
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
