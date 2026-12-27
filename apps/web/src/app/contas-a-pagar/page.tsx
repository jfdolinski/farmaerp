import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { MultiPick } from "../shell/multi-pick";
import { DUE_FILTERS, dueRange, isDueFilter, todayInBrazil } from "./due-ranges";
import { dateText, type PayableList } from "./format";
import { PayableSheet, type SheetLinks } from "./sheet";

export const metadata: Metadata = { title: "Contas a pagar · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

const STATUS_FILTERS = [
  ["open", "Em aberto"],
  ["overdue", "Vencidos"],
  ["paid", "Pagos"],
  ["all", "Todos"],
] as const;

const ORIGINS = [
  ["", "Todas"],
  ["invoice", "Notas de compra"],
  ["expense", "Despesas"],
] as const;

const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;
/** Ids separados por vírgula, só os que têm cara de id. */
const idList = (text: string) => [...new Set(text.split(",").filter((id) => UUID.test(id)))].slice(0, 200);

export default function PayablesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as contas a pagar...</p>}>
        <PayablesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function PayablesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/contas-a-pagar");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as contas a pagar...</p>}>
      <PayablesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function PayablesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "purchases.view") && !can(user, "payables.pay") && !can(user, "payables.edit") && !can(user, "payables.delete") && !can(user, "expenses.view") && !can(user, "expenses.manage")) {
    return (
      <>
        <h1>Contas a pagar</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as contas a pagar.</p>
        </section>
      </>
    );
  }
  const raw = await searchParams;
  const param = (key: string) => (typeof raw[key] === "string" ? (raw[key] as string) : "");
  const status = STATUS_FILTERS.some(([id]) => id === param("situacao")) ? param("situacao") : "open";
  const isoDate = (text: string) => (/^\d{4}-\d{2}-\d{2}$/.test(text) ? text : "");
  // Período digitado vale mais que o filtro rápido.
  const typed = { from: isoDate(param("de")), to: isoDate(param("ate")) };
  const quick = !typed.from && !typed.to && isDueFilter(param("quando")) ? (param("quando") as (typeof DUE_FILTERS)[number][0]) : null;
  const range = quick ? dueRange(todayInBrazil(), quick) : typed;
  // O link antigo (?fornecedor=) continua valendo.
  const suppliers = idList(param("fornecedores") || param("fornecedor"));
  const types = idList(param("tipos"));
  const terms = param("combinado") === "fora" ? "fora" : "";
  const origin = ORIGINS.some(([id]) => id === param("origem")) ? param("origem") : "";

  const query = new URLSearchParams({ status });
  if (param("filial")) query.set("branch", param("filial"));
  if (range.from) query.set("from", range.from);
  if (range.to) query.set("to", range.to);
  if (suppliers.length > 0) query.set("suppliers", suppliers.join(","));
  if (types.length > 0) query.set("expenseTypes", types.join(","));
  if (origin) query.set("origin", origin);
  if (terms) query.set("terms", "off");
  const [result, branches] = await Promise.all([
    apiFetch<PayableList>(`/admin/payables?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/contas-a-pagar");

  const current = {
    situacao: status,
    filial: param("filial"),
    quando: quick ?? "",
    de: typed.from,
    ate: typed.to,
    fornecedores: suppliers.join(","),
    origem: origin,
    tipos: types.join(","),
    combinado: terms,
  };
  const link = (changes: Partial<typeof current>) => {
    const next = new URLSearchParams({ ...current, ...changes });
    for (const [key, value] of [...next.entries()]) if (!value) next.delete(key);
    return `/contas-a-pagar?${next.toString()}`;
  };
  const noDates = { quando: "", de: "", ate: "" };
  const links: SheetLinks = {
    overdue: link({ situacao: "overdue", ...noDates }),
    today: link({ situacao: "open", ...noDates, quando: "hoje" }),
    week: link({ situacao: "open", ...noDates, quando: "semana" }),
    open: link({ situacao: "open", ...noDates }),
  };
  const dated = Boolean(range.from || range.to);
  const active: keyof SheetLinks | null =
    status === "overdue" && !dated ? "overdue" : status === "open" && quick === "hoje" ? "today" : status === "open" && quick === "semana" ? "week" : status === "open" && !dated ? "open" : null;
  const filtered = Boolean(current.filial || suppliers.length > 0 || types.length > 0 || origin || terms || dated);

  return (
    <>
      <div className={styles.header}>
        <h1>Contas a pagar</h1>
        <div className={styles.inline}>
          {can(user, "expenses.manage") && (
            <Link href="/contas-a-pagar/novo" className={styles.linkButton}>
              Novo título
            </Link>
          )}
          {can(user, "payables.import") && <Link href="/contas-a-pagar/importar">Importar de outro sistema</Link>}
        </div>
      </div>
      <p className={styles.hint}>
        Títulos das notas de entrada lançadas e das despesas. Clique numa célula para alterar vencimento, número e valor; desconto,
        acréscimo e taxa de boleto são digitados direto na linha. Toda mudança fica no histórico do título. Marque os títulos na
        primeira coluna para dar baixa, mesclar num boleto só ou excluir vários de uma vez; o botão Dividir, na linha, parte um título em vários.
      </p>
      <nav className={styles.inline} aria-label="Situação">
        {STATUS_FILTERS.map(([id, label]) => (
          <Link key={id} href={link({ situacao: id })} aria-current={id === status ? "page" : undefined} className={id === status ? styles.active : undefined}>
            {label}
          </Link>
        ))}
      </nav>
      <nav className={styles.inline} aria-label="Vencimento">
        <span className={styles.hint}>Vencimento:</span>
        <Link href={link(noDates)} aria-current={!dated ? "true" : undefined} className={!dated ? styles.active : undefined}>
          Qualquer data
        </Link>
        {DUE_FILTERS.map(([id, label]) => (
          <Link key={id} href={link({ ...noDates, quando: id })} aria-current={quick === id ? "true" : undefined} className={quick === id ? styles.active : undefined}>
            {label}
          </Link>
        ))}
        {dated && (
          <span className={styles.hint}>
            {range.from && range.to && range.from === range.to
              ? dateText(range.from)
              : `${range.from ? `de ${dateText(range.from)}` : ""} ${range.to ? `até ${dateText(range.to)}` : ""}`.trim()}
          </span>
        )}
      </nav>
      <form className={styles.inline} action="/contas-a-pagar">
        <input type="hidden" name="situacao" value={status} />
        {quick && <input type="hidden" name="quando" value={quick} />}
        <label>
          Filial
          <select name="filial" defaultValue={current.filial}>
            <option value="">Todas</option>
            {branches.ok &&
              branches.data.map((branch) => (
                <option key={branch.id} value={branch.id}>
                  {branch.name}
                </option>
              ))}
          </select>
        </label>
        <MultiPick key={`f${current.fornecedores}`} name="fornecedores" label="Fornecedores" options={result.ok ? result.data.suppliers : []} initial={suppliers} />
        <label>
          Origem
          <select name="origem" defaultValue={origin}>
            {ORIGINS.map(([id, label]) => (
              <option key={id} value={id}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <MultiPick key={`t${current.tipos}`} name="tipos" label="Tipos de despesa" options={result.ok ? result.data.expense_types : []} initial={types} />
        <label>
          Combinado
          <select name="combinado" defaultValue={terms}>
            <option value="">Todos</option>
            <option value="fora">Fora do combinado</option>
          </select>
        </label>
        <label>
          Período: vencimento de
          <input type="date" name="de" defaultValue={typed.from} />
        </label>
        <label>
          até
          <input type="date" name="ate" defaultValue={typed.to} />
        </label>
        <button type="submit">Filtrar</button>
        {filtered && <Link href={`/contas-a-pagar?situacao=${status}`}>Limpar filtros</Link>}
      </form>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && (
        <>
          {result.data.rows.length === 2000 && <p className={styles.hint}>Mostrando os 2000 primeiros títulos: filtre para ver o resto.</p>}
          <PayableSheet
            rows={result.data.rows}
            totals={result.data.totals}
            today={result.data.today}
            userId={user.userId}
            links={links}
            active={active}
            resetKey={query.toString()}
          />
        </>
      )}
    </>
  );
}
