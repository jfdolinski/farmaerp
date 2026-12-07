import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../../app-header";
import { ErrorNotice } from "../../../error-notice";
import type { ProductAbcSettingRow } from "../ui";
import { AbcCalculator } from "./ui";
import styles from "../../../terminais/page.module.css";

export const metadata: Metadata = { title: "Calculadora de estoque · Suri" };

type Search = Promise<{ filial?: string }>;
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
  const { filial } = await searchParams;
  const settings = await apiFetch<ProductAbcSettingRow[]>("/admin/product-abc/settings");
  if (!settings.ok) redirectIfNeeded(settings.error, PATH);
  const branches = settings.ok ? settings.data.filter((row) => row.can_manage) : [];
  const selected = branches.find((row) => row.branch_id === filial) ?? branches[0];

  return (
    <>
      {header}
      <p className={styles.hint}>
        Fase 1: curva ABC. Refaz a conta da curva com as vendas reais da filial e parâmetros de teste (período, faixas e
        expediente), para ver o efeito antes de mudar a configuração. Nada do que é feito aqui é gravado; para valer, leve os
        valores para a tela da curva ABC.
      </p>
      {!settings.ok && <ErrorNotice error={settings.error} />}
      {settings.ok && !selected && (
        <section className={styles.card}>
          <p>A calculadora é para quem configura a curva ABC de produtos. Peça essa permissão ao administrador.</p>
        </section>
      )}
      {branches.length > 1 && (
        <form action={PATH} className={styles.inline}>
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
      {/* O período da filial termina ontem (horário de Brasília): é o último dia que a conta aceita. */}
      {selected && <AbcCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} />}
    </>
  );
}
