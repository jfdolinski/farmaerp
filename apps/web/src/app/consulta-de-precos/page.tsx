import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser } from "@/lib/api";
import { SuriIcon } from "../brand/suri-mark";
import { ErrorNotice } from "../error-notice";
import { ScreenUsage } from "../shell/usage";
import { PriceLookupScreen } from "./ui";
import styles from "./page.module.css";

export const metadata: Metadata = { title: "Consulta de preços · Suri" };

type SearchParams = Promise<{ filial?: string }>;

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const PERMISSIONS = ["prices.lookup", "products.view", "sales.sell"];

/**
 * Consulta de preços: tela cheia para um aparelho da loja. Lê o código de barras e mostra o preço
 * vigente para uma venda à vista e sem cliente; o cálculo é do banco, igual ao do caixa.
 */
export default function PriceLookupPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.screen}>
      <ScreenUsage />
      <Suspense fallback={<p className={styles.choice}>Carregando a consulta...</p>}>
        <Content searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function Content({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/consulta-de-precos");
  const allowed = PERMISSIONS.some((code) => can(user, code));
  // Quem só tem a consulta (aparelho da loja) não ganha caminho para o resto da retaguarda.
  const onlyLookup = !user.permissions.some((code) => code !== "prices.lookup") && !can(user, "products.view");
  const params = await searchParams;
  const branches = allowed ? await apiFetch<{ id: string; name: string }[]>("/admin/branches") : null;
  if (branches && !branches.ok) redirectIfNeeded(branches.error, "/consulta-de-precos");
  const list = branches?.ok ? branches.data : [];
  const wanted = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const branch = list.find((item) => item.id === wanted) ?? (list.length === 1 ? list[0] : undefined);

  return (
    <>
      <header className={styles.top}>
        <span className={styles.brand}>
          <SuriIcon className={styles.brandMark} />
          suri
        </span>
        <span className={styles.topRight}>
          {branch && <span>{branch.name}</span>}
          {branch && list.length > 1 && <Link href="/consulta-de-precos">Trocar de loja</Link>}
          {!onlyLookup && <Link href="/">Voltar à retaguarda</Link>}
        </span>
      </header>
      {!allowed && <p className={styles.choice}>Você não tem permissão para consultar preços.</p>}
      {branches && !branches.ok && (
        <div className={styles.choice}>
          <ErrorNotice error={branches.error} />
        </div>
      )}
      {allowed && branches?.ok && !branch && (
        <div className={styles.choice}>
          <h1>{list.length === 0 ? "Nenhuma loja liberada para você" : "Em qual loja é a consulta?"}</h1>
          <ul className={styles.choiceList}>
            {list.map((item) => (
              <li key={item.id}>
                <Link href={`/consulta-de-precos?filial=${item.id}`}>{item.name}</Link>
              </li>
            ))}
          </ul>
        </div>
      )}
      {branch && <PriceLookupScreen key={branch.id} branchId={branch.id} />}
    </>
  );
}
