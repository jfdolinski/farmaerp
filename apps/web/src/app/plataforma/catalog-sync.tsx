"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { AutoRefresh } from "../importacoes/ui";
import styles from "../terminais/page.module.css";
import own from "./catalog-sync.module.css";
import { type CatalogSyncState, runCatalogSync } from "./actions";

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
const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/** Ligação direta com o Catálogo externo: números, últimas atualizações e "Atualizar agora". */
export function CatalogSyncPanel({ status }: { status: CatalogSyncStatus }) {
  const [state, action, pending] = useActionState<CatalogSyncState>(runCatalogSync, {});
  const running = status.runs[0]?.status === "running";
  const lastGood = status.runs.find((run) => run.status === "updated" || run.status === "unchanged");
  return (
    <>
      {running && <AutoRefresh />}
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
            <button type="submit" disabled={pending || running}>
              {running ? "Atualização em andamento..." : pending ? "Começando..." : "Atualizar agora"}
            </button>
          </form>
        )}
        {state.started && !running && <p className={styles.hint}>Atualização iniciada. A situação aparece abaixo.</p>}
        <ErrorNotice error={state.error} />
      </section>
      <section className={styles.card}>
        <h2>Últimas atualizações</h2>
        {status.runs.length === 0 ? (
          <p className={styles.hint}>Nenhuma atualização ainda.</p>
        ) : (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Início</th>
                  <th>Chave usada</th>
                  <th>Origem</th>
                  <th>Situação</th>
                  <th>Mudaram lá</th>
                  <th>Gravados</th>
                  <th>Vinculados</th>
                  <th>Recusados</th>
                  <th>Saíram</th>
                  <th>Sem vínculo, retirados</th>
                </tr>
              </thead>
              <tbody>
                {status.runs.map((run) => (
                  <tr key={run.id}>
                    <td>{when(run.startedAt)}</td>
                    <td>{run.branch}</td>
                    <td>{run.trigger === "manual" ? "Atualizar agora" : "Automática"}</td>
                    <td>
                      <span className={run.status === "failed" ? styles.warning : undefined}>{STATUS[run.status]}</span>
                      {run.message && <small className={styles.hint}>{run.message}</small>}
                    </td>
                    <td>{run.status === "updated" ? number(run.items) : "—"}</td>
                    <td>{run.status === "updated" ? number(run.changed) : "—"}</td>
                    <td>{run.linked === null || run.status === "failed" ? "—" : number(run.linked)}</td>
                    <td>{run.status === "updated" ? number(run.failed) : "—"}</td>
                    <td>{run.status === "updated" ? number(run.removed) : "—"}</td>
                    <td>{run.status === "updated" || run.status === "unchanged" ? number(run.pruned) : "—"}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </>
  );
}
