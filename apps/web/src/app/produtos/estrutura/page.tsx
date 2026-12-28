import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { AddEntryForm, CategoryRow, EntryRow, GroupRow, PriceRangeForm, ProductStructure } from "../ui";
import styles from "../../terminais/page.module.css";
import { activeTab, TabItem, Tabs } from "../../shell/tabs";

export const metadata: Metadata = { title: "Estrutura de produtos · Suri" };

type SearchParams = Promise<{ aba?: string | string[] }>;

const GROUP_KINDS: { kind: GroupRow["kind"]; tab: string; label: string; title: string; add: string }[] = [
  {
    kind: "commission",
    tab: "comissao",
    label: "Comissão",
    title: "Grupos de comissão",
    add: "Novo grupo de comissão",
  },
  {
    kind: "pricing",
    tab: "precificacao",
    label: "Precificação",
    title: "Grupos de precificação",
    add: "Novo grupo de precificação",
  },
  {
    kind: "price_family",
    tab: "familias",
    label: "Famílias de preço",
    title: "Grupos de preço (famílias)",
    add: "Nova família",
  },
  {
    kind: "purchase",
    tab: "compra",
    label: "Compra",
    title: "Grupos de compra",
    add: "Novo grupo de compra",
  },
];

export default function StructurePage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando estrutura...</p>}>
        <StructureContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

function CategoryBranch({
  category,
  categories,
  canManage,
  inherited = null,
}: {
  category: CategoryRow;
  categories: CategoryRow[];
  canManage: boolean;
  /** O nível de cima cujo intervalo de preço vale aqui. */
  inherited?: CategoryRow | null;
}) {
  const children = categories.filter((item) => item.parent_id === category.id);
  return (
    <div className={styles.device}>
      <EntryRow entity="category" id={category.id} name={category.name} canManage={canManage} />
      <PriceRangeForm category={category} inherited={inherited} canManage={canManage} />
      {children.map((child) => (
        <CategoryBranch
          key={child.id}
          category={child}
          categories={categories}
          canManage={canManage}
          inherited={category.price_change_min == null ? inherited : category}
        />
      ))}
      {canManage && category.level < 3 && (
        <AddEntryForm
          entity="category"
          parentId={category.id}
          label={category.level === 1 ? "Nova categoria" : "Nova subcategoria"}
        />
      )}
    </div>
  );
}

async function StructureContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/produtos/estrutura");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando estrutura...</p>}>
      <StructureData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function StructureData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "products.manage");

  if (!can(user, "products.view") && !canManage) {
    return (
      <>
        <h1>Estrutura de produtos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os produtos.</p>
        </section>
      </>
    );
  }

  const result = await apiFetch<ProductStructure>("/admin/product-structure");
  if (!result.ok) {
    redirectIfNeeded(result.error, "/produtos/estrutura");
    return (
      <>
        <div className={styles.header}>
          <h1>Estrutura de produtos</h1>
          <Link href="/produtos">Voltar para produtos</Link>
        </div>
        <ErrorNotice error={result.error} />
      </>
    );
  }
  const structure = result.data;
  const tabs: TabItem[] = [
    { id: "categorias", label: "Categorias" },
    ...GROUP_KINDS.map(({ tab, kind, label }) => ({
      id: tab,
      label,
      count: structure.groups.filter((group) => group.kind === kind).length,
    })),
    { id: "canais", label: "Canais de venda", count: structure.channels.length },
  ];
  const tab = activeTab(tabs, (await searchParams).aba);

  return (
    <>
      <div className={styles.header}>
        <h1>Estrutura de produtos</h1>
        <Link href="/produtos">Voltar para produtos</Link>
      </div>
      <Tabs base="/produtos/estrutura" items={tabs} active={tab}>
        {tab === "categorias" && (
          <section className={styles.card}>
            <h2>Departamentos, categorias e subcategorias</h2>
            <p className={styles.hint}>
              Intervalo de preço: na entrada de mercadoria, o produto cuja diferença entre o preço sugerido e o preço de hoje cair no
              intervalo (por exemplo, de R$ -2,50 a R$ 0,10) fica com o preço de hoje e sai da atualização de preços. Vale o do nível mais
              específico preenchido; vazio em todos, só sai da lista o produto sem diferença de preço.
            </p>
            {structure.categories
              .filter((category) => category.level === 1)
              .map((department) => (
                <CategoryBranch
                  key={department.id}
                  category={department}
                  categories={structure.categories}
                  canManage={canManage}
                />
              ))}
            {canManage && <AddEntryForm entity="category" label="Novo departamento" />}
          </section>
        )}
        {GROUP_KINDS.filter((item) => item.tab === tab).map(({ kind, title, add }) => (
          <section key={kind} className={styles.card}>
            <h2>{title}</h2>
            {kind === "purchase" && (
              <p className={styles.hint}>
                Cada grupo tem um usuário responsável. O grupo e o responsável aparecem na sugestão de compra, como filtro e nas colunas. O produto
                entra no grupo pelo cadastro ou, vários de uma vez, na <Link href="/manutencao-produtos">Manutenção de produtos</Link>.
              </p>
            )}
            {structure.groups
              .filter((group) => group.kind === kind)
              .map((group) => (
                <EntryRow
                  key={group.id}
                  entity="group"
                  id={group.id}
                  name={group.name}
                  canManage={canManage}
                  people={kind === "purchase" ? structure.people : undefined}
                  responsible={structure.responsibles.find((row) => row.groupId === group.id)}
                />
              ))}
            {canManage && <AddEntryForm entity="group" kind={kind} label={add} people={kind === "purchase" ? structure.people : undefined} />}
          </section>
        ))}
        {tab === "canais" && (
          <section className={styles.card}>
            <h2>Canais de venda</h2>
            {structure.channels.map((channel) => (
              <EntryRow key={channel.id} entity="channel" id={channel.id} name={channel.name} canManage={canManage} />
            ))}
            {canManage && <AddEntryForm entity="channel" label="Novo canal" />}
          </section>
        )}
      </Tabs>
    </>
  );
}
