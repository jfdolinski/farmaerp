"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { count, fileSize, moment } from "../importacoes/labels";
import { type Dispatch, dispatchStatus, monthText } from "./labels";

/** Envios ao contador de uma empresa, do mais novo para o mais antigo. */
export function DispatchTable({ rows, userId, companyId }: { rows: Dispatch[]; userId: string; companyId: string }) {
  const done = (row: Dispatch) => row.export_status === "done" && row.parts > 0;
  const columns: DataTableColumn<Dispatch>[] = [
    { id: "created_at", label: "Pedido em", text: (row) => moment(row.created_at), sort: (row) => row.created_at },
    { id: "period", label: "Mês", text: (row) => monthText(row.period), sort: (row) => row.period },
    { id: "status", label: "Situação", text: dispatchStatus, sort: dispatchStatus },
    { id: "trigger", label: "Origem", text: (row) => (row.trigger === "schedule" ? "Automático" : (row.user_name ?? "Retaguarda")), sort: (row) => row.trigger },
    { id: "to", label: "Enviado para", text: (row) => row.to.join(", "), sort: (row) => row.to.join(", ") },
    { id: "documents", label: "Documentos", numeric: true, text: (row) => (row.export_status === "done" ? count(row.documents) : "—"), sort: (row) => row.documents },
    { id: "parts", label: "E-mails", numeric: true, text: (row) => (done(row) ? count(row.parts) : "—"), sort: (row) => row.parts },
    { id: "bytes", label: "Tamanho", numeric: true, text: (row) => (done(row) ? fileSize(row.bytes) : "—"), sort: (row) => Number(row.bytes) },
    { id: "finished_at", label: "Terminou em", text: (row) => (row.finished_at ? moment(row.finished_at) : "—"), sort: (row) => row.finished_at ?? "" },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.contador.${companyId}.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      itemLabel={["envio", "envios"]}
      emptyText="Nenhum envio ainda."
    />
  );
}
