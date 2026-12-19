"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";

export interface LabelPrint {
  id: string;
  created_at: string;
  branch_name: string;
  template_name: string;
  user_name: string;
  label_count: number;
  product_count: number;
}

const when = (value: string) => new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

const COLUMNS: DataTableColumn<LabelPrint>[] = [
  { id: "created_at", label: "Quando", text: (print) => when(print.created_at), sort: (print) => print.created_at },
  { id: "branch", label: "Filial", text: (print) => print.branch_name, sort: (print) => print.branch_name },
  { id: "template", label: "Modelo", text: (print) => print.template_name, sort: (print) => print.template_name },
  { id: "user", label: "Quem emitiu", text: (print) => print.user_name, sort: (print) => print.user_name },
  { id: "products", label: "Produtos", numeric: true, text: (print) => String(print.product_count), sort: (print) => print.product_count },
  { id: "labels", label: "Etiquetas", numeric: true, text: (print) => String(print.label_count), sort: (print) => print.label_count },
];

/** Últimas emissões de etiquetas das filiais que a pessoa vê, na tabela padrão. */
export function History({ prints, userId }: { prints: LabelPrint[]; userId: string }) {
  return (
    <DataTable
      rows={prints}
      columns={COLUMNS}
      storageKey={`suri.tabela.etiquetas-historico.${userId}`}
      rowKey={(print) => print.id}
      defaultSort={{ id: "created_at", desc: true }}
      itemLabel={["emissão", "emissões"]}
      emptyText="Nenhuma emissão de etiquetas ainda."
    />
  );
}
