"use client";

import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../../shell/data-table-columns";
import styles from "../../terminais/page.module.css";
import { ReleaseActions } from "./ui";

export interface ReleaseRow {
  id: string;
  app: string;
  platform: string;
  app_version: string;
  size_bytes: string;
  sha256: string;
  notes: string | null;
  status: "test" | "general" | "withdrawn";
  created_at: string;
  released_at: string | null;
  withdrawn_at: string | null;
  terminals_on: number;
  applied: number;
  rolled_back: number;
}

const STATUS: Record<string, string> = {
  test: "Só terminais de teste",
  general: "Liberada para a rede",
  withdrawn: "Retirada",
};
const PLATFORM: Record<string, string> = { windows: "Windows", linux: "Linux", android: "Android" };
const APP: Record<string, string> = {
  pdv: "PDV",
  customer_display: "Tela do cliente",
  staff: "Suri Equipe",
  print_server: "Suri Impressão",
  door_counter: "Suri Contador",
};
const DOWNLOAD: Record<string, string> = {
  customer_display: "Baixado pelo QR Code do PDV",
  staff: "Baixado pelo QR Code de Minha conta",
  print_server: "Baixado em Terminais; o app instalado se atualiza sozinho",
  door_counter: "Baixado em Terminais; o app instalado baixa e oferece a versão nova",
};
const dateText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });
const sizeText = (megabytes: number) => `${megabytes.toLocaleString("pt-BR", { maximumFractionDigits: 1 })} MB`;
const appText = (row: ReleaseRow) => `${APP[row.app] ?? row.app} · ${PLATFORM[row.platform] ?? row.platform}`;

const COLUMNS: DataTableColumn<ReleaseRow>[] = [
  {
    ...textColumn<ReleaseRow>("version", "Versão", (row) => [row.app_version, appText(row), row.notes].filter(Boolean).join(" ")),
    sort: (row) => row.app_version,
    render: (row) => (
      <div className={styles.wrapCell}>
        {row.app_version}
        <small>{appText(row)}</small>
        {row.notes && <small>{row.notes}</small>}
      </div>
    ),
  },
  {
    ...textColumn<ReleaseRow>("status", "Situação", (row) => STATUS[row.status]),
    render: (row) => (
      <>
        {STATUS[row.status]}
        {row.released_at && <small>Liberada em {dateText(row.released_at)}</small>}
        {row.withdrawn_at && <small>Retirada em {dateText(row.withdrawn_at)}</small>}
      </>
    ),
  },
  dateColumn("created_at", "Publicada em", (row) => row.created_at, dateText),
  {
    id: "terminals",
    label: "Terminais",
    text: (row) => (row.app === "pdv" ? `${row.terminals_on} nesta versão` : (DOWNLOAD[row.app] ?? "")),
    sort: (row) => row.terminals_on,
    render: (row) => (
      <div className={styles.wrapCell}>
        {row.app === "pdv" ? (
          <>
            {row.terminals_on} nesta versão
            <small>{row.applied} aplicaram</small>
          </>
        ) : (
          (DOWNLOAD[row.app] ?? "")
        )}
        {row.rolled_back > 0 && <small className={styles.warning}>{row.rolled_back} voltaram à versão anterior</small>}
      </div>
    ),
  },
  {
    ...numberColumn<ReleaseRow>("size", "Arquivo", (row) => Number(row.size_bytes) / 1024 / 1024, sizeText),
    render: (row) => (
      <>
        {sizeText(Number(row.size_bytes) / 1024 / 1024)}
        <small title={row.sha256}>SHA-256 {row.sha256.slice(0, 12)}…</small>
      </>
    ),
  },
  {
    id: "actions",
    label: "Ações",
    text: () => "",
    sort: () => 0,
    render: (row) => (row.status !== "withdrawn" ? <ReleaseActions id={row.id} status={row.status} version={row.app_version} /> : null),
  },
];

/** As versões publicadas na tabela padrão; a que teve terminal voltando à anterior fica com a linha em outra cor. */
export function ReleaseTable({ rows, userId, resetKey }: { rows: ReleaseRow[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={COLUMNS}
      storageKey={`suri.tabela.versoes.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      resetKey={resetKey}
      itemLabel={["versão", "versões"]}
      emptyText="Nenhuma versão publicada."
      rowTone={(row) => (row.rolled_back > 0 ? "warning" : undefined)}
    />
  );
}
