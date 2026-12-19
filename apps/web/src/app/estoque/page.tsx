import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { BalanceRow } from "./format";
import { BalanceTable, type MovementRow, MovementTable } from "./lists";
import { BranchOption, MovementForm } from "./ui";
import styles from "../terminais/page.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";

export const metadata: Metadata = { title: "Estoque · Suri" };

const OVERVIEW_LIMIT = 200;

type SearchParams = Promise<{
  q?: string | string[];
  filial?: string | string[];
  zerados?: string | string[];
  aba?: string | string[];
}>;


export default function StockPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando estoque...</p>}>
        <StockContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function StockContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/estoque");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando estoque...</p>}>
      <StockData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function StockData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {

  if (!can(user, "stock.view")) {
    return (
      <>
        <h1>Estoque</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver o estoque.</p>
        </section>
      </>
    );
  }

  const params = await searchParams;
  const query = typeof params.q === "string" ? params.q.trim() : "";
  const branchId = typeof params.filial === "string" ? params.filial : "";
  const includeZero = params.zerados === "1";
  const canAdjust = can(user, "stock.adjust");
  const canLoss = can(user, "stock.loss");
  const canTransfer = can(user, "stock.transfer");
  const canEditBatch = can(user, "stock.batch");

  const filters = new URLSearchParams({ q: query });
  if (branchId) filters.set("branch", branchId);
  if (includeZero) filters.set("zerados", "1");

  const tabs: TabItem[] = [
    { id: "saldo", label: "Saldo" },
    { id: "movimentacoes", label: "Movimentações" },
  ];
  const tab = activeTab(tabs, params.aba);
  // Os filtros acompanham a troca de aba: a filial também filtra as movimentações.
  const keep: Record<string, string> = {};
  if (query) keep.q = query;
  if (branchId) keep.filial = branchId;
  if (includeZero) keep.zerados = "1";

  // Só busca o que a aba aberta mostra; a conferência dos saldos vale para todas as abas.
  const [balances, movements, branches, check, destinations] = await Promise.all([
    tab === "saldo" ? apiFetch<BalanceRow[]>(`/admin/stock?${filters.toString()}`) : null,
    tab === "movimentacoes"
      ? apiFetch<MovementRow[]>(`/admin/stock/movements${branchId ? `?branch=${encodeURIComponent(branchId)}` : ""}`)
      : null,
    apiFetch<BranchOption[]>("/admin/branches"),
    apiFetch<{ divergences: number }>("/admin/stock/check"),
    tab === "saldo" && canTransfer ? apiFetch<BranchOption[]>("/admin/stock/destinations") : null,
  ]);
  const main = balances ?? movements ?? branches;
  if (!main.ok) redirectIfNeeded(main.error, "/estoque");
  const branchList = branches.ok ? branches.data : [];

  return (
    <>
      <h1>Estoque</h1>

      {check.ok && check.data.divergences > 0 && (
        <section className={styles.card}>
          <p className={styles.warning} role="alert">
            Há {check.data.divergences} saldo(s) diferente(s) da soma das movimentações. Informe o suporte.
          </p>
        </section>
      )}

      <Tabs base="/estoque" items={tabs} active={tab} keep={keep}>
        {tab === "saldo" && balances && (
          <>
            {(canAdjust || canLoss || canTransfer) && (
              <section className={styles.card}>
                <h2>Registrar movimentação</h2>
                <MovementForm
                  branches={branchList}
                  canAdjust={canAdjust}
                  canLoss={canLoss}
                  canTransfer={canTransfer}
                  destinations={destinations?.ok ? destinations.data : []}
                />
              </section>
            )}
            <section className={styles.card}>
              <h2>Saldo</h2>
              <form action="/estoque" className={styles.inline}>
                <label>
                  Buscar
                  <input
                    name="q"
                    type="search"
                    size={40}
                    maxLength={200}
                    defaultValue={query}
                    placeholder="Produto, código, código de barras ou lote"
                  />
                </label>
                <label>
                  Filial
                  <select name="filial" defaultValue={branchId}>
                    <option value="">Todas</option>
                    {branchList.map((branch) => (
                      <option key={branch.id} value={branch.id}>
                        {branch.name}
                      </option>
                    ))}
                  </select>
                </label>
                <label className={styles.check}>
                  <input type="checkbox" name="zerados" value="1" defaultChecked={includeZero} />
                  Mostrar zerados
                </label>
                <button type="submit">Buscar</button>
              </form>
              {!balances.ok && <ErrorNotice error={balances.error} />}
              {balances.ok && balances.data.length === 0 && <p className={styles.hint}>Nenhum saldo encontrado.</p>}
              {balances.ok && balances.data.length > 0 && <BalanceTable rows={balances.data} canEditBatch={canEditBatch} userId={user.userId} resetKey={filters.toString()} />}
              {balances.ok && balances.data.length === OVERVIEW_LIMIT && (
                <p className={styles.warning} role="status">
                  Mostrando os {OVERVIEW_LIMIT} primeiros. Refine a busca para encontrar outros.
                </p>
              )}
            </section>
          </>
        )}

        {tab === "movimentacoes" && movements && (
          <section className={styles.card}>
            <h2>Últimas movimentações</h2>
            {!movements.ok && <ErrorNotice error={movements.error} />}
            {movements.ok && movements.data.length === 0 && <p className={styles.hint}>Nenhuma movimentação ainda.</p>}
            {movements.ok && movements.data.length > 0 && <MovementTable rows={movements.data} canAdjust={canAdjust} userId={user.userId} />}
          </section>
        )}
      </Tabs>
    </>
  );
}
