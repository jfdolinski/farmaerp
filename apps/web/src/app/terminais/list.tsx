"use client";

import Link from "next/link";
import { useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "./page.module.css";
import {
  ApproveForm,
  AuthMethodsForm,
  FixedSellerForm,
  OfflineMinutesForm,
  ProfileForm,
  ReasonAction,
  type SellerOption,
  UnblockButton,
  UpdateRingForm,
} from "./ui";

export interface MonitorRow {
  id: string;
  branch_id: string;
  auth_methods: string[];
  fixed_seller_id: string | null;
  fixed_seller_name: string | null;
  number: number | null;
  branch_name: string;
  name: string | null;
  profile: string | null;
  status: "pending" | "active" | "blocked" | "revoked";
  platform: string | null;
  device_name: string | null;
  key_storage: string | null;
  app_version: string | null;
  last_seen_at: string | null;
  connectivity: "online" | "offline";
  last_sync_at: string | null;
  outbox_pending: number | null;
  initial_load_at: string | null;
  last_pull_at: string | null;
  last_push_at: string | null;
  pending_changes: number | null;
  open_conflicts: number;
  offline_minutes: number | null;
  branch_offline_minutes: number;
  update_ring: "test" | "general";
  last_update_status: "downloaded" | "applied" | "rolled_back" | "failed" | null;
  last_update_version: string | null;
  last_update_at: string | null;
  last_update_detail: string | null;
}

/** O que a tela junta para cada terminal além da situação: as séries fiscais dele. */
export interface TerminalRow extends MonitorRow {
  series_text: string;
}

export interface TerminalPermissions {
  approve: boolean;
  block: boolean;
  revoke: boolean;
}

const UPDATE_LABELS: Record<string, string> = {
  downloaded: "baixada, aplica no próximo fechamento ou abertura",
  applied: "aplicada",
  rolled_back: "voltou à versão anterior",
  failed: "falhou",
};
const STATUS_LABELS = {
  pending: "Aguardando aprovação",
  active: "Ativo",
  blocked: "Bloqueado",
  revoked: "Revogado",
};
const PROFILE_LABELS: Record<string, string> = {
  quote: "Orçamento",
  cashier: "Caixa",
  self_service: "Autoatendimento",
};
// A central conta até 10.001 mudanças à espera, para não pesar a tela.
const LAG_LIMIT = 10000;

function lagText(count: number | null): string {
  if (count === null) return "—";
  if (count > LAG_LIMIT) return "mais de 10.000";
  return count.toLocaleString("pt-BR");
}

function formatDate(value: string | null): string {
  return value ? new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" }) : "Nunca";
}

const terminalName = (row: TerminalRow) => `${row.number ? `${row.number} · ` : ""}${row.name ?? "Sem nome"}`;
const updateText = (row: TerminalRow) =>
  row.last_update_status
    ? `${row.last_update_version}: ${UPDATE_LABELS[row.last_update_status]} em ${formatDate(row.last_update_at)}${row.last_update_detail ? ` (${row.last_update_detail})` : ""}`
    : "";

/** Situação da sincronização do terminal, em linhas curtas. */
function SyncSummary({ terminal }: { terminal: TerminalRow }) {
  if (terminal.status !== "active" && !terminal.initial_load_at) return <>—</>;
  return (
    <>
      {terminal.initial_load_at ? (
        <small>Carga inicial: {formatDate(terminal.initial_load_at)}</small>
      ) : (
        <small className={styles.warning}>Carga inicial ainda não concluída</small>
      )}
      <small>Desceu: {formatDate(terminal.last_pull_at)}</small>
      <small>Subiu: {formatDate(terminal.last_push_at)}</small>
      <small>
        A enviar: {terminal.outbox_pending ?? "—"} · A receber: {lagText(terminal.pending_changes)}
      </small>
      {terminal.open_conflicts > 0 && (
        <small>
          <Link href="/sincronizacao" className={styles.warning}>
            {terminal.open_conflicts === 1 ? "1 conflito aberto" : `${terminal.open_conflicts} conflitos abertos`}
          </Link>
        </small>
      )}
    </>
  );
}

/** Os terminais na tabela padrão; o que espera aprovação fica com a linha em outra cor. */
export function TerminalTable({
  rows,
  userId,
  sellers,
  permissions,
}: {
  rows: TerminalRow[];
  userId: string;
  sellers: SellerOption[];
  permissions: TerminalPermissions;
}) {
  const columns = useMemo<DataTableColumn<TerminalRow>[]>(
    () => [
      textColumn("branch", "Filial", (row) => row.branch_name),
      {
        ...textColumn<TerminalRow>("terminal", "Terminal", (row) =>
          [terminalName(row), row.profile && PROFILE_LABELS[row.profile], row.device_name, row.series_text, row.fixed_seller_name].filter(Boolean).join(" "),
        ),
        sort: (row) => row.number ?? 0,
        render: (row) => (
          <>
            <strong>{terminalName(row)}</strong>
            <small>
              {row.profile && PROFILE_LABELS[row.profile]}
              {row.profile && row.device_name && " · "}
              {row.device_name}
            </small>
            {row.series_text && <small>{row.series_text}</small>}
            {row.fixed_seller_id && <small>Vendedor padrão: {row.fixed_seller_name ?? "usuário sem acesso para ver"}</small>}
            {row.key_storage === "file" && <small className={styles.warning}>Chave em arquivo (proteção menor)</small>}
          </>
        ),
      },
      {
        ...textColumn<TerminalRow>("status", "Situação", (row) => STATUS_LABELS[row.status]),
        render: (row) => <span className={`${styles.badge} ${styles[row.status]}`}>{STATUS_LABELS[row.status]}</span>,
      },
      {
        ...textColumn<TerminalRow>("connectivity", "Conexão", (row) => (row.connectivity === "online" ? "Online" : "Offline")),
        render: (row) => (
          <>
            <span className={`${styles.badge} ${styles[row.connectivity]}`}>{row.connectivity === "online" ? "Online" : "Offline"}</span>
            <small>Visto: {formatDate(row.last_seen_at)}</small>
          </>
        ),
      },
      dateColumn("last_seen", "Visto em", (row) => row.last_seen_at, formatDate, { hidden: true }),
      {
        ...textColumn<TerminalRow>("version", "Versão", (row) => [row.app_version, updateText(row)].filter(Boolean).join(" ")),
        sort: (row) => row.app_version ?? "",
        render: (row) => (
          <>
            {row.app_version ?? "-"}
            {row.update_ring === "test" && <small>Terminal de teste</small>}
            {row.last_update_status && (
              <small className={row.last_update_status === "rolled_back" || row.last_update_status === "failed" ? styles.warning : undefined}>
                {updateText(row)}
              </small>
            )}
          </>
        ),
      },
      {
        id: "sync",
        label: "Sincronização",
        text: (row) => (row.open_conflicts > 0 ? "conflito" : ""),
        sort: (row) => row.last_push_at ?? "",
        render: (row) => <SyncSummary terminal={row} />,
      },
      numberColumn("outbox", "A enviar", (row) => row.outbox_pending, undefined, { hidden: true }),
      {
        id: "actions",
        label: "Ações",
        text: () => "",
        sort: () => 0,
        render: (row) => {
          const working = row.status === "active" || row.status === "blocked";
          return (
            <div className={styles.actions}>
              {row.status === "pending" && permissions.approve && (
                <>
                  <ApproveForm id={row.id} />
                  <ReasonAction id={row.id} action="revoke" label="Recusar" />
                </>
              )}
              {working && permissions.approve && row.profile && <ProfileForm id={row.id} current={row.profile} />}
              {working && permissions.approve && (
                <FixedSellerForm
                  id={row.id}
                  current={row.fixed_seller_id}
                  currentName={row.fixed_seller_name}
                  options={sellers.filter((seller) => seller.branch_id === row.branch_id)}
                />
              )}
              {working && permissions.approve && <AuthMethodsForm id={row.id} current={row.auth_methods} />}
              {working && permissions.approve && <UpdateRingForm id={row.id} current={row.update_ring} />}
              {row.status === "active" && permissions.approve && (
                <OfflineMinutesForm scope="terminal" id={row.id} current={row.offline_minutes} inherited={row.branch_offline_minutes} />
              )}
              {row.status === "active" && (
                <>
                  {permissions.block && <ReasonAction id={row.id} action="block" />}
                  {permissions.revoke && <ReasonAction id={row.id} action="revoke" />}
                </>
              )}
              {row.status === "blocked" && (
                <>
                  {permissions.block && <UnblockButton id={row.id} />}
                  {permissions.revoke && <ReasonAction id={row.id} action="revoke" />}
                </>
              )}
            </div>
          );
        },
      },
    ],
    [sellers, permissions],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.terminais.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "branch", desc: false }}
      itemLabel={["terminal", "terminais"]}
      emptyText="Nenhum terminal cadastrado."
      rowTone={(row) => (row.status === "pending" ? "warning" : undefined)}
    />
  );
}
