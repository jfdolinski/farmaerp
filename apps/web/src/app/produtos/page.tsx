import type { Metadata } from "next";
import Link from "next/link";
import { RefreshLinkedButton } from "./catalog-control";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { PRODUCT_KINDS } from "./kinds";
import { ProductTable, type ProductRow } from "./list";

export const metadata: Metadata = { title: "Produtos · Suri" };

const PAGE_LIMIT = 50;

type SearchParams = Promise<{
  q?: string | string[];
  inativos?: string | string[];
  tipo?: string | string[];
  curva?: string | string[];
}>;

const CURVE_FILTERS = [
  { value: "A", label: "A" },
  { value: "B", label: "B" },
  { value: "C", label: "C" },
  { value: "D", label: "D" },
  { value: "none", label: "Sem curva" },
];

/** Uma filial só: a letra. Várias com a mesma curva: a letra. Curvas diferentes: uma linha por filial. */
export default function ProductsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando produtos...</p>}>
        <ProductsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ProductsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/produtos");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando produtos...</p>}>
      <ProductsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ProductsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "products.manage");

  if (!can(user, "products.view") && !canManage) {
    return (
      <>
        <h1>Produtos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os produtos.</p>
        </section>
      </>
    );
  }

  const { q, inativos, tipo, curva } = await searchParams;
  const query = typeof q === "string" ? q.trim() : "";
  const showInactive = inativos === "1";
  const kind = PRODUCT_KINDS.find((k) => k.value === tipo)?.value ?? "";
  const curve = CURVE_FILTERS.find((option) => option.value === curva)?.value ?? "";
  // A tela abre vazia: a lista só vem depois de uma busca (o botão Buscar ou um filtro na URL).
  const searched = typeof q === "string" || showInactive || kind !== "" || curve !== "";
  const products: Awaited<ReturnType<typeof apiFetch<ProductRow[]>>> = searched
    ? await apiFetch<ProductRow[]>(
        `/admin/products?q=${encodeURIComponent(query)}${showInactive ? "&inativos=1" : ""}${kind ? `&tipo=${kind}` : ""}${curve ? `&curva=${curve}` : ""}`,
      )
    : { ok: true, data: [] };
  if (!products.ok) redirectIfNeeded(products.error, "/produtos");

  return (
    <>
      <div className={styles.header}>
        <h1>Produtos</h1>
        <div className={styles.nav}>
          {canManage && <Link href="/produtos/novo">Novo produto</Link>}
          {canManage && <Link href="/produtos/importar">Importar planilha</Link>}
          {canManage && <RefreshLinkedButton />}
          <Link href="/produtos/estrutura">Estrutura</Link>
          <Link href="/produtos/curva-abc">Curva ABC</Link>
        </div>
      </div>
      <section className={styles.card}>
        <form action="/produtos" className={styles.inline}>
          <label>
            Buscar
            <input
              name="q"
              type="search"
              size={50}
              maxLength={200}
              defaultValue={query}
              placeholder="Nome, código, código de barras, princípio ativo ou fabricante"
            />
          </label>
          <label>
            Tipo
            <select name="tipo" defaultValue={kind}>
              <option value="">Todos</option>
              {PRODUCT_KINDS.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Curva ABC
            <select name="curva" defaultValue={curve}>
              <option value="">Todas</option>
              {CURVE_FILTERS.map((option) => (
                <option key={option.value} value={option.value}>
                  {option.label}
                </option>
              ))}
            </select>
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="inativos" value="1" defaultChecked={showInactive} />
            Mostrar inativos
          </label>
          <button type="submit">Buscar</button>
        </form>
        {!products.ok && <ErrorNotice error={products.error} />}
        {!searched && (
          <p className={styles.hint}>Busque pelo nome, código ou código de barras para ver os produtos.</p>
        )}
        {searched && products.ok && products.data.length === 0 && (
          <p className={styles.hint}>
            {query || kind || curve ? "Nenhum produto encontrado." : "Nenhum produto cadastrado ainda."}
          </p>
        )}
        {products.ok && products.data.length > 0 && <ProductTable rows={products.data} userId={user.userId} resetKey={`${query}|${kind}|${curve}|${showInactive}`} />}
        {products.ok && products.data.length === PAGE_LIMIT && (
          <p className={styles.hint}>
            Mostrando os {PAGE_LIMIT} primeiros. Refine a busca para encontrar outros.
          </p>
        )}
      </section>
    </>
  );
}
