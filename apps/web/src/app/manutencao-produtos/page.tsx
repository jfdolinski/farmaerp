import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { STATUS_LABELS } from "../produtos/commercial-format";
import { PRODUCT_KINDS } from "../produtos/kinds";
import { ORIGINS } from "../produtos/tax";
import type { ProductStructure } from "../produtos/ui";
import styles from "../terminais/page.module.css";
import { ProductSheet } from "./grid";
import { subcategoryOptions, YES_NO, type Can, type Lists } from "./sheet-logic";

export const metadata: Metadata = { title: "Manutenção de produtos · Suri" };

const PATH = "/manutencao-produtos";

export default function ProductSheetPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a planilha...</p>}>
        <SheetContent />
      </Suspense>
    </main>
  );
}

async function SheetContent() {
  const user = await requireUser(PATH);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a planilha...</p>}>
      <SheetData user={user} />
    </Shell>
  );
}

async function SheetData({ user }: { user: CurrentUser }) {
  if (!can(user, "products.view") && !can(user, "products.manage")) {
    return (
      <>
        <h1>Manutenção de produtos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os produtos.</p>
        </section>
      </>
    );
  }
  const [options, structure] = await Promise.all([
    apiFetch<{ can: Can; manufacturers: string[]; branches: { id: string; name: string }[] }>("/admin/product-sheet/options"),
    apiFetch<ProductStructure>("/admin/product-structure"),
  ]);
  for (const result of [options, structure]) if (!result.ok) redirectIfNeeded(result.error, PATH);
  if (!options.ok || !structure.ok) {
    return (
      <>
        <h1>Manutenção de produtos</h1>
        {!options.ok ? <ErrorNotice error={options.error} /> : !structure.ok && <ErrorNotice error={structure.error} />}
      </>
    );
  }

  const { categories, groups, units } = structure.data;
  const groupsOf = (kind: string) => groups.filter((group) => group.kind === kind).map((group) => ({ value: group.id, label: group.name }));
  const lists: Lists = {
    categoryId: subcategoryOptions(categories),
    priceFamilyId: groupsOf("price_family"),
    pricingGroupId: groupsOf("pricing"),
    commissionGroupId: groupsOf("commission"),
    purchaseGroupId: groupsOf("purchase"),
    kind: PRODUCT_KINDS.map(({ value, label }) => ({ value, label })),
    // A célula mostra a sigla, como no cadastro; o nome da unidade também é aceito.
    unit: units.map((unit) => ({ value: unit.code, label: unit.code, aliases: [unit.name] })),
    soldByWeight: YES_NO,
    usesPmc: YES_NO,
    onlineSaleBlocked: YES_NO,
    taxOrigin: ORIGINS.map((label, code) => ({ value: code, label: `${code} - ${label}`, aliases: [String(code), label] })),
    status: Object.entries(STATUS_LABELS).map(([value, label]) => ({ value, label })),
  };
  const tree = categories
    .map(({ id, parent_id, level, name }) => ({ id, parent_id, level, name }))
    .sort((a, b) => a.name.localeCompare(b.name, "pt-BR"));
  const { can: allowed, manufacturers, branches } = options.data;

  return <ProductSheet userId={user.userId} can={allowed} lists={lists} manufacturers={manufacturers} categories={tree} branches={branches} />;
}
