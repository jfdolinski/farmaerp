"use client";

import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { TenantActions } from "./ui";

export interface TenantRow {
  group_id: string;
  name: string;
  created_at: string;
  companies: { legal_name: string; trade_name: string; cnpj_root: string }[];
  branch_count: number;
  user_count: number;
  admin_email: string | null;
}

const dateText = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const dateTime = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
const rootText = (root: string) => `${root.slice(0, 2)}.${root.slice(2, 5)}.${root.slice(5, 8)}`;
/** CNPJ com a pontuação; o alfanumérico tem letras nas 12 primeiras posições. */
const formatCnpj = (value: string) => value.replace(/^([0-9A-Z]{2})([0-9A-Z]{3})([0-9A-Z]{3})([0-9A-Z]{4})(\d{2})$/, "$1.$2.$3/$4-$5");
const formatPhone = (value: string) => value.replace(/^(\d{2})(\d{4,5})(\d{4})$/, "($1) $2-$3");

const TENANT_COLUMNS: DataTableColumn<TenantRow>[] = [
  textColumn("name", "Cliente", (row) => row.name),
  {
    ...textColumn<TenantRow>("companies", "Empresas (raiz do CNPJ)", (row) =>
      row.companies.map((company) => `${company.trade_name || company.legal_name} ${rootText(company.cnpj_root)} ${company.cnpj_root}`).join(" "),
    ),
    render: (row) =>
      row.companies.map((company) => (
        <div key={company.cnpj_root}>
          {company.trade_name || company.legal_name}
          <span className={styles.hint}> · {rootText(company.cnpj_root)}</span>
        </div>
      )),
  },
  numberColumn("branches", "Filiais", (row) => row.branch_count),
  numberColumn("users", "Usuários", (row) => row.user_count),
  textColumn("admin", "Administrador", (row) => row.admin_email),
  dateColumn("created_at", "Desde", (row) => row.created_at, dateText),
  { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (row) => <TenantActions groupId={row.group_id} name={row.name} /> },
];

/** Os clientes da plataforma na tabela padrão. */
export function TenantTable({ rows, userId }: { rows: TenantRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={TENANT_COLUMNS}
      storageKey={`suri.tabela.plataforma-clientes.${userId}`}
      rowKey={(row) => row.group_id}
      defaultSort={{ id: "name", desc: false }}
      itemLabel={["cliente", "clientes"]}
      emptyText="Nenhum cliente ainda."
    />
  );
}

export interface SignupRow {
  id: string;
  cnpj: string;
  /** Nome, e-mail e WhatsApp somem 90 dias depois do cadastro (retenção). */
  name: string | null;
  email: string | null;
  whatsapp: string | null;
  status: "unknown_cnpj" | "no_mail" | "limited" | "pending" | "sent" | "failed" | "confirmed";
  client_name: string | null;
  branch_name: string | null;
  last_error: string | null;
  created_at: string;
  sent_at: string | null;
  confirmed_at: string | null;
  anonymized_at: string | null;
  /** Chegou depois da última vez que este administrador abriu a lista. */
  is_new: boolean;
}

const SIGNUP_STATUS: Record<SignupRow["status"], string> = {
  confirmed: "Finalizado",
  sent: "E-mail enviado, aguardando finalizar",
  pending: "Na fila de envio",
  failed: "E-mail não enviado",
  limited: "Sem envio (limite de envios da filial)",
  no_mail: "Sem envio (filial sem e-mail configurado)",
  unknown_cnpj: "CNPJ não é cliente",
};

const SIGNUP_COLUMNS: DataTableColumn<SignupRow>[] = [
  {
    ...dateColumn<SignupRow>("created_at", "Quando", (row) => row.created_at, dateTime),
    render: (row) => (
      <>
        {dateTime(row.created_at)}
        {row.is_new && <small className={styles.warning}>Novo</small>}
      </>
    ),
  },
  textColumn("name", "Nome", (row) => row.name ?? "Dados removidos"),
  { ...textColumn<SignupRow>("cnpj", "CNPJ", (row) => `${formatCnpj(row.cnpj)} ${row.cnpj}`), render: (row) => formatCnpj(row.cnpj) },
  {
    ...textColumn<SignupRow>("client", "Cliente", (row) => [row.client_name, row.branch_name].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        {row.client_name}
        {row.branch_name && <small>{row.branch_name}</small>}
      </>
    ),
  },
  textColumn("email", "E-mail", (row) => row.email),
  textColumn("whatsapp", "WhatsApp", (row) => (row.whatsapp ? formatPhone(row.whatsapp) : "")),
  {
    ...textColumn<SignupRow>("status", "Situação", (row) => [SIGNUP_STATUS[row.status], row.status === "failed" && row.last_error].filter(Boolean).join(" ")),
    render: (row) => (
      <>
        {SIGNUP_STATUS[row.status]}
        {row.status === "confirmed" && row.confirmed_at && <small>em {dateTime(row.confirmed_at)}</small>}
        {row.status === "failed" && row.last_error && <small>{row.last_error}</small>}
        {row.anonymized_at && <small>dados removidos em {dateTime(row.anonymized_at)}</small>}
      </>
    ),
  },
];

/** Os cadastros da tela de entrada na tabela padrão; o que chegou depois da última visita fica com a linha em outra cor. */
export function SignupTable({ rows, userId }: { rows: SignupRow[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={SIGNUP_COLUMNS}
      storageKey={`suri.tabela.plataforma-cadastros.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created_at", desc: true }}
      itemLabel={["cadastro", "cadastros"]}
      emptyText="Nenhum cadastro ainda."
      rowTone={(row) => (row.is_new ? "warning" : undefined)}
    />
  );
}
