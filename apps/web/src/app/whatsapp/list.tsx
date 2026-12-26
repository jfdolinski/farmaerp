"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import { blockNumber, cancelMessage, unblockNumber, type WhatsappState } from "./actions";
import { failureText, MESSAGE_KIND, MESSAGE_STATUS, phoneText, type BlockedNumber, type WhatsappMessage } from "./labels";
import { ReasonInput } from "../shell/reason-input";

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

function RowButton({ id, action, label, pendingLabel, title }: {
  id: string;
  action: (previous: WhatsappState, form: FormData) => Promise<WhatsappState>;
  label: string;
  pendingLabel: string;
  title: string;
}) {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(action, {});
  return (
    <form action={run}>
      <input type="hidden" name="id" value={id} />
      <button type="submit" disabled={pending} aria-label={title}>
        {pending ? pendingLabel : label}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

const MESSAGE_COLUMNS: DataTableColumn<WhatsappMessage>[] = [
  dateColumn("created", "Pedida em", (row) => row.created_at, when),
  textColumn("branch", "Filial", (row) => row.branch_name),
  textColumn("to", "Para", (row) => `${row.to_phone}${row.to_name ? ` ${row.to_name}` : ""}`),
  textColumn("kind", "Tipo", (row) => MESSAGE_KIND[row.kind] ?? row.kind),
  textColumn("body", "Mensagem", (row) => row.body),
  textColumn("status", "Situação", (row) => MESSAGE_STATUS[row.status] ?? row.status),
  numberColumn("attempts", "Tentativas", (row) => row.attempts),
  textColumn("error", "Motivo", (row) => failureText(row.last_error)),
  dateColumn("sent", "Enviada em", (row) => row.sent_at, when),
  dateColumn("delivered", "Entregue em", (row) => row.delivered_at, when),
  dateColumn("read", "Lida em", (row) => row.read_at, when),
  textColumn("by", "Quem pediu", (row) => row.requested_by ?? ""),
  {
    id: "cancel",
    label: "Cancelar",
    text: () => "",
    sort: () => 0,
    render: (row) =>
      row.status === "pending" ? (
        <RowButton id={row.id} action={cancelMessage} label="Cancelar" pendingLabel="Cancelando..." title={`Cancelar a mensagem para ${row.to_phone}`} />
      ) : null,
  },
];

export function MessageTable({ rows, userId, resetKey }: { rows: WhatsappMessage[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={MESSAGE_COLUMNS}
      storageKey={`suri.tabela.whatsapp-mensagens.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created", desc: true }}
      resetKey={resetKey}
      itemLabel={["mensagem", "mensagens"]}
      emptyText="Nenhuma mensagem no período."
      rowTone={(row) => (row.status === "failed" ? "warning" : undefined)}
    />
  );
}

const BLOCKED_COLUMNS: DataTableColumn<BlockedNumber>[] = [
  textColumn("phone", "Telefone", (row) => phoneText(row.phone)),
  textColumn("reason", "Motivo", (row) => row.reason ?? ""),
  dateColumn("created", "Desde", (row) => row.created_at, when),
  textColumn("author", "Quem incluiu", (row) => row.author ?? ""),
  {
    id: "remove",
    label: "Voltar a enviar",
    text: () => "",
    sort: () => 0,
    render: (row) => <RowButton id={row.id} action={unblockNumber} label="Tirar da lista" pendingLabel="Tirando..." title={`Tirar ${phoneText(row.phone)} da lista`} />,
  },
];

export function BlockedTable({ rows, userId }: { rows: BlockedNumber[]; userId: string }) {
  return (
    <DataTable
      rows={rows}
      columns={BLOCKED_COLUMNS}
      storageKey={`suri.tabela.whatsapp-bloqueados.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "created", desc: true }}
      itemLabel={["número", "números"]}
      emptyText="Nenhum número na lista."
    />
  );
}

/** Inclui um número que pediu para não receber mensagens. */
export function BlockForm() {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(blockNumber, {});
  return (
    <form action={run} className={styles.stack} autoComplete="off">
      <div className={styles.grid}>
        <label>
          Telefone com DDD
          <input name="phone" type="tel" required maxLength={20} placeholder="(41) 99999-0000" />
        </label>
        <label>
          Motivo (opcional)
          <ReasonInput place="whatsapp.optout" />
        </label>
      </div>
      <button type="submit" disabled={pending}>
        {pending ? "Incluindo..." : "Não enviar para este número"}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}
