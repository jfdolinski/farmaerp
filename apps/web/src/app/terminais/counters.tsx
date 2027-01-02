"use client";

import { useActionState, useMemo } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { textColumn } from "../shell/data-table-columns";
import { ErrorNotice } from "../error-notice";
import { type ActionState, type CounterLinkState, createCounterLink, removeCounter } from "./actions";
import { batteryReading, degrees, temperatureReading, type HealthReading } from "./counter-health";
import styles from "./page.module.css";

/** Celular com o Suri Contador, como o banco manda (v_counter_device). */
export interface CounterRow {
  id: string;
  branch_id: string;
  branch_name: string;
  name: string;
  station: "desk" | "door" | null;
  app_version: string | null;
  last_seen_at: string | null;
  connectivity: "pending" | "offline" | "counting" | "idle";
  battery_percent: number | null;
  is_charging: boolean | null;
  temperature: string | null;
  frame_rate: string | null;
  max_temperature_24h: string | null;
  min_battery_24h: number | null;
}

const number = (value: string | null) => (value === null ? null : Number(value));
const STATE = {
  counting: { text: "● Contando", tone: "online" },
  idle: { text: "◐ Ligado, sem contar", tone: "pending" },
  offline: { text: "○ Offline", tone: "offline" },
  pending: { text: "… Esperando o código", tone: "pending" },
} as const;
const STATION = { desk: "Balcão", door: "Porta" } as const;
const seenText = (value: string | null) =>
  value ? new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" }) : "Nunca";

function Reading({ value, detail }: { value: HealthReading; detail?: string }) {
  return (
    <>
      <span className={`${styles.badge} ${styles[value.tone]}`}>{value.text}</span>
      {detail && <small>{detail}</small>}
    </>
  );
}

function RemoveForm({ id }: { id: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(removeCounter, {});
  return (
    <details className={styles.reason}>
      <summary>Remover</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>O celular para de mandar números. O que ele já contou continua no Painel. Para voltar, gere um código novo.</p>
        <button type="submit" disabled={pending} className={styles.danger}>
          Remover da lista
        </button>
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

/** Gera o código para digitar no celular. */
export function CounterLinkForm({ branches }: { branches: { id: string; name: string }[] }) {
  const [state, action, pending] = useActionState<CounterLinkState, FormData>(createCounterLink, {});
  return (
    <>
      <form action={action} className={styles.inline}>
        <label>
          Filial
          <select name="branchId" required defaultValue={branches.length === 1 ? branches[0].id : ""}>
            <option value="" disabled>
              Selecione
            </option>
            {branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Onde o celular fica
          <input name="name" required maxLength={60} placeholder="BALCÃO PRINCIPAL" autoComplete="off" />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Gerando..." : "Gerar código"}
        </button>
      </form>
      <ErrorNotice error={state.error} />
      {state.code && state.expiresAt && (
        <p role="status">
          No celular, toque em <strong>Ligar ao Suri web</strong> e digite <strong className={styles.linkCode}>{state.code}</strong>. Vale até{" "}
          {new Date(state.expiresAt).toLocaleTimeString("pt-BR", { timeZone: "America/Sao_Paulo", timeStyle: "short" })} e uma vez só.
        </p>
      )}
    </>
  );
}

/** Os celulares com o Suri Contador: se estão contando, a bateria e a temperatura. */
export function CounterTable({ rows, userId, canRemove }: { rows: CounterRow[]; userId: string; canRemove: boolean }) {
  const columns = useMemo<DataTableColumn<CounterRow>[]>(
    () => [
      textColumn("branch", "Filial", (row) => row.branch_name),
      textColumn("name", "Celular", (row) => row.name),
      textColumn("station", "Função", (row) => (row.station ? STATION[row.station] : "—")),
      {
        ...textColumn<CounterRow>("connectivity", "Situação", (row) => STATE[row.connectivity].text),
        render: (row) => <Reading value={STATE[row.connectivity]} detail={`Visto: ${seenText(row.last_seen_at)}`} />,
      },
      {
        ...textColumn<CounterRow>("battery", "Bateria", (row) => batteryReading(row.battery_percent, row.is_charging).text),
        sort: (row) => row.battery_percent ?? -1,
        render: (row) => (
          <Reading
            value={batteryReading(row.battery_percent, row.is_charging)}
            detail={row.min_battery_24h === null ? undefined : `Menor em 24 horas: ${row.min_battery_24h}%`}
          />
        ),
      },
      {
        ...textColumn<CounterRow>("temperature", "Temperatura", (row) => temperatureReading(number(row.temperature)).text),
        sort: (row) => number(row.temperature) ?? -100,
        render: (row) => (
          <Reading
            value={temperatureReading(number(row.temperature))}
            detail={row.max_temperature_24h === null ? undefined : `Maior em 24 horas: ${degrees(Number(row.max_temperature_24h))}`}
          />
        ),
      },
      textColumn("rate", "Imagens por segundo", (row) => (row.frame_rate === null ? "—" : row.frame_rate.replace(".", ","))),
      textColumn("version", "Versão", (row) => row.app_version ?? "—"),
      ...(canRemove ? [{ id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (row: CounterRow) => <RemoveForm id={row.id} /> }] : []),
    ],
    [canRemove],
  );
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.suri-contador.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "branch", desc: false }}
      itemLabel={["celular", "celulares"]}
      emptyText="Nenhum celular com o Suri Contador."
    />
  );
}
