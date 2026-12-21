"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { CatalogThumb } from "./images";
import { kindLabel } from "./kinds";

export interface ProductRow {
  id: string;
  code: string;
  display_name: string;
  catalog_product_id: string | null;
  active_ingredient: string | null;
  manufacturer: string | null;
  primary_barcode: string | null;
  main_image_id: string | null;
  online_sale_blocked: boolean;
  all_inactive: boolean;
  kind: string;
  department: string | null;
  category: string | null;
  subcategory: string | null;
  price_family: string | null;
  pricing_group: string | null;
  commission_group: string | null;
  /** Saldo somado das filiais que a pessoa vê; vazio para quem não vê estoque. */
  stock: string | null;
  /** Curva ABC em cada filial que a pessoa vê; vazio para quem está sem curva. */
  curves: { branch: string; curve: string }[];
  created_at: string;
  /** Última mudança nos dados do cadastro (preço, estoque e status por filial não contam). */
  updated_at: string;
}

const quantity = (value: string) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3 });
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const grouping = (product: ProductRow) => [product.department, product.category, product.subcategory].filter(Boolean).join(" › ");
const notes = (product: ProductRow) =>
  [!product.catalog_product_id && "Sem Catálogo", product.all_inactive && "Inativo em todas as filiais"].filter((line): line is string => Boolean(line));

/** Uma curva só quando é igual em todas as filiais; senão, a de cada filial. */
function curveLines(curves: ProductRow["curves"]): string[] {
  if (curves.length === 0) return [];
  if (new Set(curves.map((row) => row.curve)).size === 1) return [curves[0].curve];
  return curves.map((row) => `${row.branch}: ${row.curve}`);
}

const text = (id: string, label: string, value: (product: ProductRow) => string | null, hidden = false): DataTableColumn<ProductRow> => ({
  id,
  label,
  hidden,
  text: (product) => value(product) ?? "",
  sort: (product) => value(product) ?? "",
});

const COLUMNS: DataTableColumn<ProductRow>[] = [
  {
    id: "image",
    label: "Imagem",
    text: () => "",
    sort: (product) => (product.main_image_id ? 0 : 1),
    render: (product) => <CatalogThumb id={product.main_image_id} alt={product.display_name} />,
  },
  { id: "code", label: "Código", numeric: true, text: (product) => product.code, sort: (product) => Number(product.code) || 0 },
  {
    id: "name",
    label: "Produto",
    text: (product) => `${product.display_name} ${notes(product).join(" ")}`.trim(),
    sort: (product) => product.display_name,
    render: (product) => (
      <>
        <Link href={`/produtos/${product.id}`}>{product.display_name}</Link>
        {notes(product).map((line) => (
          <small key={line} className={styles.warning}>
            {" "}
            {line}
          </small>
        ))}
      </>
    ),
  },
  text("active_ingredient", "Princípio ativo", (product) => product.active_ingredient),
  { id: "kind", label: "Tipo", hidden: true, text: (product) => kindLabel(product.kind), sort: (product) => kindLabel(product.kind) },
  text("manufacturer", "Fabricante", (product) => product.manufacturer),
  text("barcode", "Código de barras", (product) => product.primary_barcode),
  { id: "grouping", label: "Agrupamento", text: grouping, sort: grouping },
  text("price_family", "Família de preço", (product) => product.price_family),
  text("pricing_group", "Grupo de preço", (product) => product.pricing_group),
  text("commission_group", "Grupo de comissão", (product) => product.commission_group, true),
  {
    id: "curve",
    label: "Curva ABC",
    text: (product) => curveLines(product.curves).join(", "),
    sort: (product) => curveLines(product.curves).join(", ") || "Z",
  },
  {
    id: "stock",
    label: "Estoque",
    numeric: true,
    text: (product) => (product.stock === null ? "" : quantity(product.stock)),
    sort: (product) => Number(product.stock ?? 0),
  },
  { id: "created_at", label: "Cadastro", hidden: true, text: (product) => day(product.created_at), sort: (product) => product.created_at },
  { id: "updated_at", label: "Atualização", hidden: true, text: (product) => day(product.updated_at), sort: (product) => product.updated_at },
];

/** Os produtos encontrados na tabela padrão. */
export function ProductTable({ rows, userId, resetKey }: { rows: ProductRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.produtos.${userId}`}
      rowKey={(product) => product.id}
      defaultSort={{ id: "name", desc: false }}
      resetKey={resetKey}
      itemLabel={["produto", "produtos"]}
      emptyText="Nenhum produto encontrado."
    />
  );
}
