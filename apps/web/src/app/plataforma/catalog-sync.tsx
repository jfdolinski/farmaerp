"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { AutoRefresh } from "../importacoes/ui";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { dateColumn, numberColumn, textColumn } from "../shell/data-table-columns";
import styles from "../terminais/page.module.css";
import own from "./catalog-sync.module.css";
import { type CatalogRelinkState, type CatalogSyncState, relinkCatalog, runCatalogSync } from "./actions";
import {
  ALL_GROUPS,
  relinkConfirmText,
  relinkFailureText,
  type RelinkGroup,
  type RelinkProgress,
  type RelinkRun,
  relinkRunningText,
  relinkSummary,
} from "./catalog-relink";

export interface CatalogSyncRun {
  id: string;
  trigger: "schedule" | "manual";
  branch: string;
  status: "running" | "unchanged" | "updated" | "failed";
  startedAt: string;
  finishedAt: string | null;
  items: number | null;
  changed: number | null;
  failed: number | null;
  removed: number | null;
  pruned: number | null;
  linked: number | null;
  message: string | null;
}

export interface CatalogSyncStatus {
  configured: boolean;
  items: number;
  pending: number;
  removed: number;
  imagesDue: number;
  branches: number;
  branchesWithKey: number;
  withoutKey: string[];
  runs: CatalogSyncRun[];
}

const STATUS: Record<CatalogSyncRun["status"], string> = {
  running: "Em andamento",
  unchanged: "Sem mudanças",
  updated: "Atualizada",
  failed: "Falhou",
};
const number = (value: number | null) => (value ?? 0).toLocaleString("pt-BR");
const updated = (run: CatalogSyncRun) => run.status === "updated";
/** Número que só vale quando a atualização trouxe mudanças; fora disso a célula fica em branco. */
const runCount = (id: string, label: string, value: (run: CatalogSyncRun) => number | null, valid: (run: CatalogSyncRun) => boolean = updated) =>
  numberColumn<CatalogSyncRun>(id, label, (run) => (valid(run) ? (value(run) ?? 0) : null));
const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

const RUN_COLUMNS: DataTableColumn<CatalogSyncRun>[] = [
  dateColumn("started_at", "Início", (run) => run.startedAt, when),
  textColumn("branch", "Chave usada", (run) => run.branch),
  textColumn("trigger", "Origem", (run) => (run.trigger === "manual" ? "Atualizar agora" : "Automática")),
  {
    ...textColumn<CatalogSyncRun>("status", "Situação", (run) => [STATUS[run.status], run.message].filter(Boolean).join(" ")),
    render: (run) => (
      <>
        <span className={run.status === "failed" ? styles.warning : undefined}>{STATUS[run.status]}</span>
        {run.message && <small>{run.message}</small>}
      </>
    ),
  },
  runCount("items", "Mudaram lá", (run) => run.items),
  runCount("changed", "Gravados", (run) => run.changed),
  runCount("linked", "Vinculados", (run) => run.linked, (run) => run.linked !== null && run.status !== "failed"),
  runCount("failed", "Recusados", (run) => run.failed),
  runCount("removed", "Saíram", (run) => run.removed),
  runCount("pruned", "Sem vínculo, retirados", (run) => run.pruned, (run) => run.status === "updated" || run.status === "unchanged"),
];

/** Ligação direta com o Catálogo externo: números, últimas atualizações e "Atualizar agora". */
export function CatalogSyncPanel({
  status,
  userId,
  relinks,
}: {
  status: CatalogSyncStatus;
  userId: string;
  relinks?: { groups: RelinkGroup[]; runs: RelinkRun[]; progress: RelinkProgress | null } | null;
}) {
  const [state, action, pending] = useActionState<CatalogSyncState>(runCatalogSync, {});
  const running = status.runs[0]?.status === "running";
  const relinking = relinks?.progress?.running === true;
  const lastGood = status.runs.find((run) => run.status === "updated" || run.status === "unchanged");
  return (
    <>
      {(running || relinking) && <AutoRefresh />}
      <section className={styles.card}>
        <h2>Ligação com o Catálogo</h2>
        {!status.configured ? (
          <p className={styles.warning}>
            A ligação com o Catálogo não está configurada. Informe o endereço do Catálogo na variável CATALOG_URL da API e
            publique de novo.
          </p>
        ) : (
          <p className={styles.hint}>
            A busca do cadastro vai direto ao Catálogo, com a chave da filial de quem cadastra. Todo dia são
            atualizados só os produtos vinculados com estoque e os serviços. Nota de compra importada e produto que volta a
            ter estoque são atualizados na hora. &quot;Atualizar agora&quot; atualiza todos, com ou sem estoque. A
            atualização vale para todos os clientes (a filial da lista é só a dona da chave usada) e vincula sozinha
            os produtos sem Catálogo, pelo código de barras principal, nos clientes com chave.{" "}
            {lastGood ? `Última atualização boa: ${when(lastGood.startedAt)}.` : "Ainda não houve atualização."}
          </p>
        )}
        <dl className={own.facts}>
          <div>
            <dt>Itens guardados</dt>
            <dd>{number(status.items)}</dd>
          </div>
          <div>
            <dt>Pendentes no Catálogo</dt>
            <dd>{number(status.pending)}</dd>
          </div>
          <div>
            <dt>Saíram do Catálogo</dt>
            <dd>{number(status.removed)}</dd>
          </div>
          <div>
            <dt>Imagens a trazer</dt>
            <dd>{number(status.imagesDue)}</dd>
          </div>
          <div>
            <dt>Filiais com chave</dt>
            <dd>
              {number(status.branchesWithKey)} de {number(status.branches)}
            </dd>
          </div>
        </dl>
        {status.withoutKey.length > 0 && (
          <p className={styles.warning}>
            Filiais sem chave do Catálogo (cadastram em Fiscal, na aba Catálogo): {status.withoutKey.join(", ")}
            {status.branches - status.branchesWithKey > status.withoutKey.length ? " e outras." : "."}
          </p>
        )}
        {status.configured && (
          <form action={action}>
            <button type="submit" disabled={pending || running || relinking}>
              {running ? "Atualização em andamento..." : pending ? "Começando..." : "Atualizar agora"}
            </button>
          </form>
        )}
        {state.started && !running && <p className={styles.hint}>Atualização iniciada. A situação aparece abaixo.</p>}
        <ErrorNotice error={state.error} />
      </section>
      {relinks && <CatalogRelinkCard groups={relinks.groups} runs={relinks.runs} progress={relinks.progress} syncing={running} />}
      <section className={styles.card}>
        <h2>Últimas atualizações</h2>
        {status.runs.length === 0 ? (
          <p className={styles.hint}>Nenhuma atualização ainda.</p>
        ) : (
          <DataTable
            rows={status.runs}
            columns={RUN_COLUMNS}
            storageKey={`suri.tabela.catalogo-atualizacoes.${userId}`}
            rowKey={(run) => run.id}
            defaultSort={{ id: "started_at", desc: true }}
            itemLabel={["atualização", "atualizações"]}
            emptyText="Nenhuma atualização ainda."
            rowTone={(run) => (run.status === "failed" ? "warning" : undefined)}
          />
        )}
      </section>
    </>
  );
}

/**
 * Refazer vínculos: tira todos os vínculos com o Catálogo do cliente escolhido (ou de todos) e vincula de
 * novo pelo código de barras principal. Pergunta antes; mostra o resultado e as últimas vezes.
 */
function CatalogRelinkCard({
  groups,
  runs,
  progress,
  syncing,
}: {
  groups: RelinkGroup[];
  runs: RelinkRun[];
  progress: RelinkProgress | null;
  syncing: boolean;
}) {
  const [state, action, pending] = useActionState<CatalogRelinkState, FormData>(relinkCatalog, {});
  const relinking = progress?.running === true;
  const failure = progress && !relinking ? relinkFailureText(progress) : "";
  return (
    <section className={styles.card}>
      <h2>Refazer vínculos</h2>
      <p className={styles.hint}>
        Tira todos os vínculos com o Catálogo, inclusive os feitos à mão e os com dados próprios, e vincula de novo pela regra
        de hoje: só pelo código de barras principal. O que não voltar fica sem Catálogo, para vincular à mão.
      </p>
      <form
        action={action}
        onSubmit={(event) => {
          const groupId = String(new FormData(event.currentTarget).get("groupId") ?? "");
          if (!groupId || !window.confirm(relinkConfirmText(groupId, groups))) event.preventDefault();
        }}
      >
        <label>
          Cliente
          <select name="groupId" defaultValue="" required>
            <option value="" disabled>
              Escolha o cliente
            </option>
            <option value={ALL_GROUPS}>Todos os clientes</option>
            {groups.map((group) => (
              <option key={group.group_id} value={group.group_id}>
                {group.name} ({group.linked.toLocaleString("pt-BR")} de {group.products.toLocaleString("pt-BR")} vinculados)
              </option>
            ))}
          </select>
        </label>{" "}
        <button type="submit" disabled={pending || syncing || relinking}>
          {pending || relinking ? "Refazendo..." : "Refazer vínculos"}
        </button>
      </form>
      {syncing && <p className={styles.hint}>Espere a atualização do Catálogo terminar.</p>}
      {progress && relinking && <p className={styles.hint}>{relinkRunningText(progress)}</p>}
      {progress && !relinking && progress.results.length > 0 && (
        <p className={styles.hint}>
          Último resultado ({when(progress.finishedAt ?? progress.startedAt)}): {relinkSummary(progress)}
        </p>
      )}
      {failure && <p className={styles.warning}>{failure}</p>}
      <ErrorNotice error={state.error} />
      {runs.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Quando</th>
                <th>Cliente</th>
                <th>Quem</th>
                <th>Retirados</th>
                <th>Vinculados de novo</th>
                <th>Sem Catálogo</th>
              </tr>
            </thead>
            <tbody>
              {runs.map((run) => (
                <tr key={run.id}>
                  <td>{when(run.occurred_at)}</td>
                  <td>{run.group_name}</td>
                  <td>{run.user_name ?? "—"}</td>
                  <td>{number(run.unlinked)}</td>
                  <td>{number(run.relinked)}</td>
                  <td>{number(run.without_catalog)}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </section>
  );
}
