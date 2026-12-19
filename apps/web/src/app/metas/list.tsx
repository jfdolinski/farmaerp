"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { RemoveTargetButton } from "./ui";

export interface Target {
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
const pctText = (target: Target) => `${target.pct.toLocaleString("pt-BR", { maximumFractionDigits: 1 })}%`;
const amount = (id: string, label: string, value: (target: Target) => number | null): DataTableColumn<Target> => ({
  id,
  label,
  numeric: true,
  text: (target) => (value(target) === null ? "" : amountText(target, value(target) as number)),
  sort: (target) => value(target) ?? 0,
});

/** As metas do mês na tabela padrão; `current` (mês de hoje) mostra o que falta por dia e a projeção. */
export function TargetTable({ rows, current, userId, resetKey }: { rows: Target[]; current: boolean; userId: string; resetKey: string }) {
  const columns: DataTableColumn<Target>[] = [
    textColumn("branch", "Filial", (target) => target.branch_name),
    textColumn("seller", "Para quem", (target) => target.seller_name ?? "A filial toda"),
    textColumn("kind", "Tipo", kindText),
    textColumn("subject", "Alvo", subject),
    amount("amount", "Meta", (target) => target.amount),
    amount("achieved", "Atingido", (target) => target.achieved),
    {
      id: "pct",
      label: "%",
      numeric: true,
      text: pctText,
      sort: (target) => target.pct,
      render: (target) => (
        <>
          <span className={target.pct >= 100 ? styles.success : undefined}>{pctText(target)}</span>
          <br />
          <progress value={Math.max(0, Math.min(100, target.pct))} max={100} aria-label={`Atingido de ${subject(target)}`} />
        </>
      ),
    },
    ...(current
      ? [
          amount("per_day_left", "Falta por dia", (target) => target.per_day_left),
          {
            ...amount("projection", "Projeção do mês", (target) => target.projection),
            render: (target: Target) =>
              target.projection === null ? null : (
                <>
                  {amountText(target, target.projection)}
                  <small className={target.projection >= target.amount ? undefined : styles.warning}>
                    {target.projection >= target.amount ? " bate a meta" : " abaixo da meta"}
                  </small>
                </>
              ),
          },
        ]
      : []),
    {
      id: "actions",
      label: "Ações",
      text: () => "",
      sort: (target) => (target.can_manage ? 0 : 1),
      render: (target) => (target.can_manage ? <RemoveTargetButton id={target.id} label={`${subject(target)} (${target.seller_name ?? target.branch_name})`} /> : null),
    },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.metas.${userId}`}
      rowKey={(target) => target.id}
      defaultSort={{ id: "branch", desc: false }}
      resetKey={resetKey}
      itemLabel={["meta", "metas"]}
      emptyText="Nenhuma meta neste mês."
    />
  );
}
