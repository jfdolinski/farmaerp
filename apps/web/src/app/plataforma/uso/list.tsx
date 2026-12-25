"use client";

import Link from "next/link";
import { DataTable, type DataTableColumn } from "../../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../../shell/data-table-columns";
import styles from "../../terminais/page.module.css";
import { APP_NAMES, type BranchUsage, changeText, type ClientUsage, COUNTED_APPS, type ScreenRow, type UsageBoard } from "./labels";

type UsageDay = UsageBoard["days"][number];

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });
const dayText = (value: string) => value.split("-").reverse().join("/");

/** Uma linha por cliente, inclusive os que não usaram no período. */
export function ClientTable({ board, userId, detailHref }: { board: UsageBoard; userId: string; detailHref: string }) {
  const change = (row: ClientUsage) => changeText(row.opened, row.previous_opened, board);
  const columns: DataTableColumn<ClientUsage>[] = [
    {
      ...textColumn<ClientUsage>("name", "Cliente", (row) => row.name),
      render: (row) => <Link href={`${detailHref}&cliente=${row.group_id}`}>{row.name}</Link>,
    },
    dateColumn("last", "Último uso", (row) => row.last_used_at, when),
    numberColumn("days", "Dias com uso", (row) => row.days),
    numberColumn("people", "Pessoas", (row) => row.people),
    numberColumn("opened", "Telas abertas", (row) => row.opened),
    ...(COUNTED_APPS.length > 1
      ? COUNTED_APPS.map((app) => numberColumn<ClientUsage>(`app_${app}`, APP_NAMES[app], (row) => row.apps[app] ?? 0))
      : []),
    numberColumn("print_days", "Suri Impressão (dias ligado)", (row) => row.print_days ?? 0),
    numberColumn("previous", "No período anterior", (row) => row.previous_opened),
    {
      ...textColumn<ClientUsage>("change", "Comparação", change),
      render: (row) => <span className={change(row).startsWith("Caiu") ? styles.warning : undefined}>{change(row)}</span>,
    },
  ];
  return (
    <DataTable
      rows={board.clients}
      columns={columns}
      storageKey={`suri.tabela.uso.clientes.${userId}`}
      rowKey={(row) => row.group_id}
      defaultSort={{ id: "opened", desc: true }}
      itemLabel={["cliente", "clientes"]}
      emptyText="Nenhum cliente."
    />
  );
}

/** Uma linha por tela; as que ninguém abriu aparecem com zero. */
export function ScreenTable({ rows, userId, oneClient = false, resetKey }: { rows: ScreenRow[]; userId: string; oneClient?: boolean; resetKey: string }) {
  const columns: DataTableColumn<ScreenRow>[] = [
    textColumn("name", "Tela", (row) => row.name),
    ...(COUNTED_APPS.length > 1 ? [textColumn<ScreenRow>("app", "Aplicativo", (row) => APP_NAMES[row.app])] : []),
    numberColumn("opened", "Vezes aberta", (row) => row.opened),
    ...(oneClient ? [] : [numberColumn<ScreenRow>("clients", "Clientes", (row) => row.clients)]),
    numberColumn("people", "Pessoas", (row) => row.people),
    dateColumn("last", "Última vez", (row) => row.last_opened_at, when),
    textColumn("tabs", "Abas abertas", (row) => row.tabs),
    textColumn("path", "Endereço", (row) => row.path, { hidden: true }),
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.uso.telas.${oneClient ? "cliente." : ""}${userId}`}
      rowKey={(row) => row.key}
      defaultSort={{ id: "opened", desc: true }}
      resetKey={resetKey}
      itemLabel={["tela", "telas"]}
      emptyText="Nenhuma tela."
    />
  );
}

/** O PDV e a tela do cliente em cada filial. */
export function BranchTable({ rows, userId, resetKey }: { rows: BranchUsage[]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={rows}
      columns={[
        textColumn<BranchUsage>("branch", "Filial", (row) => row.name),
        textColumn<BranchUsage>("app", "Aplicativo", (row) => APP_NAMES[row.app]),
        numberColumn<BranchUsage>("opened", "Telas abertas", (row) => row.opened),
        numberColumn<BranchUsage>("people", "Pessoas", (row) => row.people),
        numberColumn<BranchUsage>("days", "Dias com uso", (row) => row.days),
        dateColumn<BranchUsage>("last", "Último uso", (row) => row.last_opened_at, when),
      ]}
      storageKey={`suri.tabela.uso.filiais.${userId}`}
      rowKey={(row) => `${row.branch_id}|${row.app}`}
      defaultSort={{ id: "branch", desc: false }}
      resetKey={resetKey}
      itemLabel={["linha", "linhas"]}
      emptyText="Nenhum uso do PDV no período."
    />
  );
}

/** O uso dia a dia do cliente. */
export function DayTable({ days, userId, resetKey }: { days: UsageBoard["days"]; userId: string; resetKey: string }) {
  return (
    <DataTable
      rows={days}
      columns={[
        dateColumn<UsageDay>("day", "Dia", (row) => row.day, dayText),
        numberColumn<UsageDay>("opened", "Telas abertas", (row) => row.opened),
        numberColumn<UsageDay>("people", "Pessoas", (row) => row.people),
      ]}
      storageKey={`suri.tabela.uso.dias.${userId}`}
      rowKey={(row) => row.day}
      defaultSort={{ id: "day", desc: true }}
      resetKey={resetKey}
      itemLabel={["dia", "dias"]}
      emptyText="Nenhum dia no período."
    />
  );
}
