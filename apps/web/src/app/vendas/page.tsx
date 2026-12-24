import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { brl, FISCAL_FILTERS, SITUATION_LABELS } from "./labels";
import { SaleTable, type SaleRow } from "./list";

export const metadata: Metadata = { title: "Vendas · Suri" };


type SearchParams = Promise<{ de?: string; ate?: string; filial?: string; alertas?: string; situacao?: string; nota?: string; cupom?: string }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const today = () => new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });

export default function SalesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando vendas...</p>}>
        <SalesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function SalesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/vendas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando vendas...</p>}>
      <SalesData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function SalesData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "sales.view")) {
    return (
      <>
        <h1>Vendas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as vendas.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : today();
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : from;
  const branch = typeof params.filial === "string" ? params.filial : "";
  const onlyAlerts = params.alertas === "1";
  const situation = typeof params.situacao === "string" && params.situacao in SITUATION_LABELS ? params.situacao : "";
  const fiscal = typeof params.nota === "string" && Object.hasOwn(FISCAL_FILTERS, params.nota) ? params.nota : "";
  const print = params.cupom === "nao_confirmado";
  const query = new URLSearchParams({
    from,
    to,
    ...(branch ? { branch } : {}),
    ...(situation ? { situacao: situation } : {}),
    ...(fiscal ? { nota: fiscal } : {}),
    ...(print ? { cupom: "unconfirmed" } : {}),
  });
  const [sales, branches] = await Promise.all([
    apiFetch<SaleRow[]>(`/admin/sales?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!sales.ok) redirectIfNeeded(sales.error, "/vendas");
  const rows = sales.ok ? sales.data.filter((row) => !onlyAlerts || row.alert_count > 0) : [];
  // A cancelada aparece na lista, mas não soma.
  const total = rows.filter((row) => row.situation !== "canceled").reduce((sum, row) => sum + Number(row.total), 0);
  const canceled = rows.filter((row) => row.situation === "canceled").length;

  return (
    <>
      <h1>Vendas</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Vendas que chegaram dos PDVs, pela hora em que aconteceram na loja. A nota fiscal fica pendente até a emissão
          pelo PDV. Os alertas mostram o que a central achou ao receber: a venda vale, mas merece uma olhada.
        </p>
        <form action="/vendas" className={styles.inline}>
          <label>
            De
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(branches.ok ? branches.data : []).map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Situação
            <select name="situacao" defaultValue={situation}>
              <option value="">Todas</option>
              {Object.entries(SITUATION_LABELS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Nota fiscal
            <select name="nota" defaultValue={fiscal}>
              <option value="">Todas</option>
              {Object.entries(FISCAL_FILTERS).map(([value, label]) => (
                <option key={value} value={value}>
                  {label}
                </option>
              ))}
            </select>
          </label>
          <label>
            Cupom
            <select name="cupom" defaultValue={print ? "nao_confirmado" : ""}>
              <option value="">Todos</option>
              <option value="nao_confirmado">Não confirmado</option>
            </select>
          </label>
          <label>
            <input type="checkbox" name="alertas" value="1" defaultChecked={onlyAlerts} />
            Só com alerta
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {!sales.ok && <ErrorNotice error={sales.error} />}
        {sales.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma venda com estes filtros.</p>}
        {rows.length > 0 && (
          <>
            <p>
              <strong>{rows.length.toLocaleString("pt-BR")}</strong> {rows.length === 1 ? "venda" : "vendas"} ·{" "}
              <strong>{brl(total)}</strong>
              {canceled > 0 && ` (${canceled === 1 ? "1 cancelada fora do total" : `${canceled} canceladas fora do total`})`}
            </p>
            <SaleTable rows={rows} userId={user.userId} resetKey={query.toString()} />
          </>
        )}
        {sales.ok && sales.data.length >= 500 && (
          <p className={styles.warning}>A lista mostra as 500 vendas mais recentes com estes filtros. Diminua o período para ver todas.</p>
        )}
      </section>
    </>
  );
}
