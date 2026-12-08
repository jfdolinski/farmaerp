import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../../app-header";
import { ErrorNotice } from "../../../error-notice";
import type { ProductAbcSettingRow } from "../ui";
import { AverageCalculator } from "./average-ui";
import type { CoverageList, MinMaxSettings } from "./minmax-logic";
import { MinMaxCalculator } from "./minmax-ui";
import { AbcCalculator } from "./ui";
import styles from "../../../terminais/page.module.css";

export const metadata: Metadata = { title: "Calculadora de estoque · Suri" };

type Search = Promise<{ filial?: string; aba?: string }>;
const PATH = "/produtos/curva-abc/calculadora";

export default function AbcCalculatorPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a calculadora...</p>}>
        <AbcCalculatorContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function AbcCalculatorContent({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a calculadora...</p>}>
      <AbcCalculatorData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function AbcCalculatorData({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  const header = (
    <div className={styles.header}>
      <h1>Calculadora de estoque</h1>
      <Link href="/produtos/curva-abc">Voltar para a curva ABC</Link>
    </div>
  );
  if (!can(user, "products.view")) {
    return (
      <>
        {header}
        <section className={styles.card}>
          <p>Você não tem permissão para ver produtos.</p>
        </section>
      </>
    );
  }
  const { filial, aba } = await searchParams;
  const tab = aba === "media" || aba === "minmax" ? aba : "curva";
  const settings = await apiFetch<ProductAbcSettingRow[]>("/admin/product-abc/settings");
  if (!settings.ok) redirectIfNeeded(settings.error, PATH);
  const branches = settings.ok ? settings.data.filter((row) => row.can_manage) : [];
  const selected = branches.find((row) => row.branch_id === filial) ?? branches[0];
  const coverage = selected && tab === "minmax" ? await apiFetch<CoverageList>(`/admin/product-abc/coverage/${selected.branch_id}`) : null;
  if (coverage && !coverage.ok) redirectIfNeeded(coverage.error, PATH);
  const saved = selected && tab === "minmax" ? await apiFetch<MinMaxSettings>(`/admin/product-abc/minmax-settings/${selected.branch_id}`) : null;
  if (saved && !saved.ok) redirectIfNeeded(saved.error, PATH);

  return (
    <>
      {header}
      <p className={styles.hint}>
        Refaz as contas do estoque com as vendas reais da filial e parâmetros de teste, para ver o efeito antes de mudar a
        configuração. As simulações não gravam nada; na fase 3 ficam guardados os dias de cobertura e, quando você mandar gravar, o mínimo e o máximo dos produtos.
      </p>
      {!settings.ok && <ErrorNotice error={settings.error} />}
      {settings.ok && !selected && (
        <section className={styles.card}>
          <p>A calculadora é para quem configura a curva ABC de produtos. Peça essa permissão ao administrador.</p>
        </section>
      )}
      {branches.length > 1 && (
        <form action={PATH} className={styles.inline}>
          {tab !== "curva" && <input type="hidden" name="aba" value={tab} />}
          <label>
            Filial
            <select name="filial" defaultValue={selected?.branch_id}>
              {branches.map((row) => (
                <option key={row.branch_id} value={row.branch_id}>
                  {row.branch_name}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {selected && (
        <nav className={styles.inline} aria-label="Fases da calculadora">
          {[
            { key: "curva", label: "Fase 1: curva ABC" },
            { key: "media", label: "Fase 2: média mensal" },
            { key: "minmax", label: "Fase 3: mínimo e máximo" },
          ].map((item) =>
            item.key === tab ? (
              <strong key={item.key} aria-current="page">
                {item.label}
              </strong>
            ) : (
              <Link key={item.key} href={`${PATH}?filial=${selected.branch_id}${item.key === "curva" ? "" : `&aba=${item.key}`}`}>
                {item.label}
              </Link>
            ),
          )}
        </nav>
      )}
      {/* O período da filial termina ontem (horário de Brasília): é o último dia que a conta aceita. */}
      {selected && tab === "curva" && <AbcCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} />}
      {coverage && !coverage.ok && <ErrorNotice error={coverage.error} />}
      {saved && !saved.ok && <ErrorNotice error={saved.error} />}
      {selected && tab === "minmax" && coverage?.ok && saved?.ok && (
        <MinMaxCalculator
          key={selected.branch_id}
          setting={selected}
          yesterday={selected.period_to.slice(0, 10)}
          coverage={coverage.data}
          saved={saved.data}
        />
      )}
      {selected && tab === "media" && <AverageCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} />}
    </>
  );
}
