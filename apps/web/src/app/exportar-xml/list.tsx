"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { count, fileSize, moment } from "../importacoes/labels";
import { type ExportRow, kindsText, periodText, STATUS_LABELS } from "./labels";
import own from "./page.module.css";

const statusText = (row: ExportRow, failure: Record<string, string>) =>
  row.status === "failed" ? `Falhou: ${failure[row.error_code ?? ""] ?? "tente de novo"}${row.error_code ? ` (${row.error_code})` : ""}` : STATUS_LABELS[row.status];
const scope = (row: ExportRow) => `${row.company_name} · ${row.branch_name ?? `${row.branches} filiais`}`;

/** O que baixar: nada enquanto monta, o arquivo (ou as partes) quando está pronta. */
function Files({ row }: { row: ExportRow }) {
  if (row.status === "expired") return <>Vencida: peça de novo</>;
  if (row.status !== "done") return <>—</>;
  if (row.parts === 0) return <>Nenhum documento no período</>;
  return (
    <span className={own.parts}>
      {Array.from({ length: row.parts }, (_, index) => (
        // Download direto: o navegador não troca de página.
        <a key={index} href={`/exportar-xml/arquivo/${row.id}/${index + 1}`} download>
          {row.parts === 1 ? "Baixar arquivo" : `Parte ${index + 1}`}
        </a>
      ))}
    </span>
  );
}

/** Exportações pedidas, da mais nova para a mais antiga. `failure` traz o texto de cada código de falha. */
export function ExportTable({ rows, userId, failure }: { rows: ExportRow[]; userId: string; failure: Record<string, string> }) {
  const columns: DataTableColumn<ExportRow>[] = [
    { id: "created_at", label: "Pedida em", text: (row) => moment(row.created_at), sort: (row) => row.created_at },
    // Logo no começo: a tabela é larga e o download não pode ficar escondido na rolagem.
    { id: "files", label: "Arquivo", text: () => "", sort: (row) => row.parts, render: (row) => <Files row={row} /> },
    { id: "scope", label: "Empresa e filial", text: scope, sort: scope },
    { id: "period", label: "Período", text: (row) => periodText(row.date_from, row.date_to), sort: (row) => row.date_from },
    { id: "kinds", label: "Tipos", text: (row) => kindsText(row.kinds), sort: (row) => kindsText(row.kinds) },
    { id: "origin", label: "Origem", text: (row) => (row.origin === "manual" ? (row.user_name ?? "Retaguarda") : "Envio ao contador"), sort: (row) => row.origin },
    { id: "status", label: "Situação", text: (row) => statusText(row, failure), sort: (row) => statusText(row, failure) },
    { id: "documents", label: "Documentos", numeric: true, text: (row) => (row.status === "done" ? count(row.documents) : "—"), sort: (row) => row.documents },
    { id: "bytes", label: "Tamanho", numeric: true, text: (row) => (row.status === "done" && row.parts > 0 ? fileSize(row.bytes) : "—"), sort: (row) => Number(row.bytes) },
    { id: "expires_at", label: "Disponível até", text: (row) => (row.status === "done" && row.parts > 0 ? moment(row.expires_at) : "—"), sort: (row) => row.expires_at ?? "" },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.exportar-xml.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      itemLabel={["exportação", "exportações"]}
      emptyText="Nenhuma exportação pedida."
    />
  );
}
