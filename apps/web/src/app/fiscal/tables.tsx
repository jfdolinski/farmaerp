import Link from "next/link";
import { apiFetch, redirectIfNeeded } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { nbsText, ncmText } from "../produtos/tax";
import styles from "../terminais/page.module.css";
import { RefreshTablesButton } from "./tables-refresh";

interface TableStatus {
  kind: "ncm" | "nbs";
  status: "running" | "ok" | "failed" | null;
  started_at: string | null;
  finished_at: string | null;
  last_ok_at: string | null;
  total: number | null;
  changed: number | null;
  message: string | null;
  codes: string;
  rules: string | null;
}

interface NcmRow {
  code: string;
  description: string;
  active: boolean;
  states: string;
  incomplete: string;
  products: string;
}

interface NbsRow {
  code: string;
  description: string;
  active: boolean;
  lc116_item: string | null;
  iss_rate: string | null;
  municipalities: number;
  products: string;
}

interface ProductRef {
  id: string;
  code: number;
  name: string;
  linked: boolean;
}

interface NcmRule {
  state: string;
  status: "ok" | "incomplete";
  message: string | null;
  cest: string | null;
  cfop: string | null;
  icms_cst: string | null;
  icms_csosn: string | null;
  icms_rate: string | null;
  icms_base_reduction: string | null;
  fcp_rate: string | null;
  st_mva: string | null;
  st_rate: string | null;
  pis_cst: string | null;
  pis_rate: string | null;
  cofins_cst: string | null;
  cofins_rate: string | null;
  ipi_cst: string | null;
  ipi_rate: string | null;
  ibs_cbs_cst: string | null;
  class_trib: string | null;
  ibs_state_rate: string | null;
  ibs_city_rate: string | null;
  cbs_rate: string | null;
  notes: string | null;
  updated_at: string;
}

interface NcmDetail {
  code: string;
  description: string;
  notes: string | null;
  active: boolean;
  rules: NcmRule[];
  branch_states: string[];
  products_total: number;
  products: ProductRef[];
}

interface NbsMunicipality {
  ibge: string;
  uf: string;
  municipality: string;
  iss_rate: string | null;
  ibs_mun_rate: string | null;
  ibs_mun_reduction: string | null;
}

interface NbsDetail {
  code: string;
  description: string;
  notes: string | null;
  active: boolean;
  values: Record<string, string | null>;
  municipalities: NbsMunicipality[];
  products_total: number;
  products: ProductRef[];
}

export interface TablesQuery {
  kind: "ncm" | "nbs";
  query: string;
  used: boolean;
  code: string;
}

const when = (value: string) =>
  new Date(value).toLocaleString("pt-BR", {
    timeZone: "America/Sao_Paulo",
    day: "2-digit",
    month: "2-digit",
    year: "numeric",
    hour: "2-digit",
    minute: "2-digit",
  });

const count = (value: string | number | null) => Number(value ?? 0).toLocaleString("pt-BR");
const plural = (value: string | number | null, one: string, many: string) =>
  `${count(value)} ${Number(value ?? 0) === 1 ? one : many}`;

// Os números do Catálogo vêm como texto, às vezes com vírgula.
const rate = (value: string | null | undefined) => {
  if (value === null || value === undefined || value === "") return null;
  const number = Number(String(value).replace(",", "."));
  return Number.isNaN(number) ? value : `${number.toLocaleString("pt-BR", { maximumFractionDigits: 4 })}%`;
};

const join = (parts: (string | null | false | undefined)[]) => parts.filter(Boolean).join(" · ");

const TABLE_NAMES = { ncm: "NCM", nbs: "NBS" } as const;

function statusText(row: TableStatus) {
  if (!row.status) return "Ainda não baixada.";
  if (row.status === "running") return `Baixando agora (começou em ${when(row.started_at ?? "")}).`;
  const last = row.last_ok_at ? `Última atualização em ${when(row.last_ok_at)}` : "Nunca atualizada";
  if (row.status === "failed") return `A última tentativa falhou: ${row.message ?? "sem resposta do Catálogo"}. ${last}.`;
  return `${last}: ${count(row.total)} recebidos, ${count(row.changed)} mudaram.`;
}

/** Situação das duas tabelas e o botão de baixar na hora. */
function TablesStatus({ rows, configured, canManage }: { rows: TableStatus[]; configured: boolean; canManage: boolean }) {
  return (
    <section className={styles.card}>
      <h2>Tabelas do Catálogo</h2>
      <p className={styles.hint}>
        A tributação de cada produto vem da regra do NCM dele no estado da filial (ou da NBS, no serviço). As tabelas
        são baixadas do Catálogo uma vez por dia.
      </p>
      <div className={styles.tableWrap}>
        <table>
          <tbody>
            {rows.map((row) => (
              <tr key={row.kind}>
                <th scope="row">{TABLE_NAMES[row.kind]}</th>
                <td>
                  {join([
                    plural(row.codes, "código", "códigos"),
                    row.kind === "ncm" && plural(row.rules, "regra por estado", "regras por estado"),
                  ])}
                </td>
                <td className={row.status === "failed" || !row.status ? styles.warning : undefined}>{statusText(row)}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      {!configured && (
        <p className={styles.warning}>A ligação com o Catálogo não está ligada no servidor: as tabelas não são baixadas.</p>
      )}
      {configured && canManage && <RefreshTablesButton running={rows.some((row) => row.status === "running")} />}
    </section>
  );
}

function searchHref(params: TablesQuery, code?: string) {
  const query = new URLSearchParams({ aba: "ncm", tipo: params.kind });
  if (params.query) query.set("q", params.query);
  if (params.used) query.set("usados", "1");
  if (code) query.set("codigo", code);
  return `/fiscal?${query.toString()}`;
}

function SearchForm({ params }: { params: TablesQuery }) {
  return (
    <form action="/fiscal" className={styles.inline}>
      <input type="hidden" name="aba" value="ncm" />
      <label>
        Tabela
        <select name="tipo" defaultValue={params.kind}>
          <option value="ncm">NCM (mercadorias)</option>
          <option value="nbs">NBS (serviços)</option>
        </select>
      </label>
      <label>
        Buscar
        <input
          name="q"
          type="search"
          size={36}
          maxLength={100}
          defaultValue={params.query}
          placeholder="Código (com ou sem pontos) ou parte da descrição"
        />
      </label>
      <label className={styles.check}>
        <input type="checkbox" name="usados" value="1" defaultChecked={params.used} />
        Só os usados nos produtos
      </label>
      <button type="submit">Buscar</button>
    </form>
  );
}

function ProductList({ total, products }: { total: number; products: ProductRef[] }) {
  if (total === 0) return <p className={styles.hint}>Nenhum produto do cadastro usa este código.</p>;
  return (
    <>
      <h3>
        Produtos com este código: {count(total)}
        {total > products.length ? ` (mostrando ${products.length})` : ""}
      </h3>
      <ul className={styles.bullets}>
        {products.map((product) => (
          <li key={product.id}>
            <Link href={`/produtos/${product.id}?aba=tributacao`}>
              {product.code} · {product.name}
            </Link>
            {!product.linked && <span className={styles.hint}> (sem Catálogo)</span>}
          </li>
        ))}
      </ul>
    </>
  );
}

function NcmDetailView({ detail, back }: { detail: NcmDetail; back: string }) {
  const mine = new Set(detail.branch_states);
  return (
    <section className={styles.card}>
      <p>
        <Link href={back}>Voltar à busca</Link>
      </p>
      <h2>
        NCM {ncmText(detail.code)} <small className={styles.hint}>{detail.description}</small>
      </h2>
      {!detail.active && <p className={styles.warning}>Este NCM saiu da tabela do Catálogo e não vale mais.</p>}
      {detail.notes && <p className={styles.hint}>{detail.notes}</p>}
      {detail.rules.length === 0 ? (
        <p className={styles.warning}>O Catálogo não tem regra deste NCM em nenhum estado.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Estado</th>
                <th>CEST</th>
                <th>CFOP</th>
                <th>ICMS</th>
                <th>ST</th>
                <th>PIS e COFINS</th>
                <th>IPI</th>
                <th>IBS/CBS</th>
              </tr>
            </thead>
            <tbody>
              {detail.rules.map((rule) => (
                <tr key={rule.state}>
                  <th scope="row">
                    {rule.state}
                    {mine.has(rule.state) && <span className={styles.badge}>Filiais</span>}
                  </th>
                  {rule.status === "incomplete" ? (
                    <td colSpan={7} className={styles.warning}>
                      Regra incompleta: {rule.message}
                    </td>
                  ) : (
                    <>
                      <td>{rule.cest ?? "—"}</td>
                      <td>{rule.cfop}</td>
                      <td>
                        {join([
                          `CST ${rule.icms_cst} / CSOSN ${rule.icms_csosn}`,
                          rate(rule.icms_rate),
                          rule.icms_base_reduction && `redução ${rate(rule.icms_base_reduction)}`,
                          rule.fcp_rate && `FCP ${rate(rule.fcp_rate)}`,
                        ])}
                      </td>
                      <td>{join([rule.st_mva && `MVA ${rate(rule.st_mva)}`, rate(rule.st_rate)]) || "—"}</td>
                      <td>
                        {join([
                          `PIS ${rule.pis_cst} ${rate(rule.pis_rate) ?? ""}`.trim(),
                          `COFINS ${rule.cofins_cst} ${rate(rule.cofins_rate) ?? ""}`.trim(),
                        ])}
                      </td>
                      <td>{join([rule.ipi_cst && `CST ${rule.ipi_cst}`, rate(rule.ipi_rate)]) || "—"}</td>
                      <td>
                        {rule.ibs_cbs_cst
                          ? join([
                              `CST ${rule.ibs_cbs_cst}`,
                              rule.class_trib && `cClassTrib ${rule.class_trib}`,
                              rule.ibs_state_rate && `IBS UF ${rate(rule.ibs_state_rate)}`,
                              rule.ibs_city_rate && `IBS mun. ${rate(rule.ibs_city_rate)}`,
                              rule.cbs_rate && `CBS ${rate(rule.cbs_rate)}`,
                            ])
                          : "—"}
                      </td>
                    </>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <p className={styles.hint}>
        O caixa usa o CST do ICMS no regime normal e o CSOSN no Simples. Para corrigir uma regra, ajuste no Catálogo: a
        mudança chega na próxima atualização da tabela.
      </p>
      <ProductList total={detail.products_total} products={detail.products} />
    </section>
  );
}

const NBS_VALUES: [string, string][] = [
  ["item_lc116", "Item da LC 116"],
  ["iss_rate", "ISS"],
  ["cst_pis", "CST do PIS"],
  ["pis_rate", "PIS"],
  ["cst_cofins", "CST da COFINS"],
  ["cofins_rate", "COFINS"],
  ["cst_ibs_cbs", "CST do IBS/CBS"],
  ["c_class_trib", "cClassTrib"],
  ["ibs_uf_rate", "IBS estadual"],
  ["ibs_mun_rate", "IBS municipal"],
  ["cbs_rate", "CBS"],
];

const RATE_KEYS = new Set(["iss_rate", "pis_rate", "cofins_rate", "ibs_uf_rate", "ibs_mun_rate", "cbs_rate"]);

function NbsDetailView({ detail, back }: { detail: NbsDetail; back: string }) {
  const values = NBS_VALUES.filter(([key]) => detail.values[key]);
  return (
    <section className={styles.card}>
      <p>
        <Link href={back}>Voltar à busca</Link>
      </p>
      <h2>
        NBS {nbsText(detail.code)} <small className={styles.hint}>{detail.description}</small>
      </h2>
      {!detail.active && <p className={styles.warning}>Esta NBS saiu da tabela do Catálogo e não vale mais.</p>}
      {detail.notes && <p className={styles.hint}>{detail.notes}</p>}
      {values.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <tbody>
              {values.map(([key, label]) => (
                <tr key={key}>
                  <th scope="row">{label}</th>
                  <td>{RATE_KEYS.has(key) ? rate(detail.values[key]) : detail.values[key]}</td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <h3>Por município</h3>
      {detail.municipalities.length === 0 ? (
        <p className={styles.hint}>Sem alíquota própria de município: valem as de cima.</p>
      ) : (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Município</th>
                <th>ISS</th>
                <th>IBS municipal</th>
              </tr>
            </thead>
            <tbody>
              {detail.municipalities.map((item) => (
                <tr key={`${item.uf}-${item.ibge}`}>
                  <td>{item.ibge ? `${item.municipality} (${item.uf}) · ${item.ibge}` : `Todos os municípios de ${item.uf}`}</td>
                  <td>{rate(item.iss_rate) ?? "—"}</td>
                  <td>
                    {join([rate(item.ibs_mun_rate), item.ibs_mun_reduction && `redução ${rate(item.ibs_mun_reduction)}`]) ||
                      "—"}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      <ProductList total={detail.products_total} products={detail.products} />
    </section>
  );
}

function Results({ params, ncm, nbs }: { params: TablesQuery; ncm: NcmRow[] | null; nbs: NbsRow[] | null }) {
  const rows = ncm ?? nbs ?? [];
  if (rows.length === 0) {
    return (
      <p className={styles.hint}>
        {params.query || params.used ? "Nenhum código encontrado." : "A tabela ainda está vazia."}
      </p>
    );
  }
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Código</th>
            <th>Descrição</th>
            {ncm ? <th>Estados com regra</th> : <th>Item da LC 116 · ISS</th>}
            <th>Produtos</th>
          </tr>
        </thead>
        <tbody>
          {ncm?.map((row) => (
            <tr key={row.code}>
              <td>
                <Link href={searchHref(params, row.code)}>{ncmText(row.code)}</Link>
              </td>
              <td>
                {row.description}
                {!row.active && <span className={styles.badge}>Fora da tabela</span>}
              </td>
              <td>
                {count(row.states)}
                {Number(row.incomplete) > 0 && <span className={styles.warning}> · {count(row.incomplete)} incompleta(s)</span>}
              </td>
              <td>{count(row.products)}</td>
            </tr>
          ))}
          {nbs?.map((row) => (
            <tr key={row.code}>
              <td>
                <Link href={searchHref(params, row.code)}>{nbsText(row.code)}</Link>
              </td>
              <td>
                {row.description}
                {!row.active && <span className={styles.badge}>Fora da tabela</span>}
              </td>
              <td>{join([row.lc116_item, rate(row.iss_rate)]) || "—"}</td>
              <td>{count(row.products)}</td>
            </tr>
          ))}
        </tbody>
      </table>
      {rows.length === 100 && <p className={styles.hint}>Mostrando os 100 primeiros. Refine a busca.</p>}
    </div>
  );
}

/** Aba NCM e NBS do Fiscal: situação das tabelas, busca e o detalhe de um código. */
export async function FiscalTables({ params, canManage }: { params: TablesQuery; canManage: boolean }) {
  const search = new URLSearchParams({ q: params.query });
  if (params.used) search.set("usados", "1");
  const detailPath = params.code ? `/admin/fiscal/${params.kind}/${encodeURIComponent(params.code)}` : null;
  const [status, list, detail] = await Promise.all([
    apiFetch<{ configured: boolean; tables: TableStatus[] }>("/admin/fiscal/tables"),
    detailPath ? null : apiFetch<NcmRow[] | NbsRow[]>(`/admin/fiscal/${params.kind}?${search.toString()}`),
    detailPath ? apiFetch<NcmDetail | NbsDetail>(detailPath) : null,
  ]);
  if (!status.ok) redirectIfNeeded(status.error, "/fiscal?aba=ncm");
  const back = searchHref(params);
  return (
    <>
      {status.ok ? (
        <TablesStatus rows={status.data.tables} configured={status.data.configured} canManage={canManage} />
      ) : (
        <ErrorNotice error={status.error} />
      )}
      {detail &&
        (detail.ok ? (
          params.kind === "ncm" ? (
            <NcmDetailView detail={detail.data as NcmDetail} back={back} />
          ) : (
            <NbsDetailView detail={detail.data as NbsDetail} back={back} />
          )
        ) : (
          <section className={styles.card}>
            <p>
              <Link href={back}>Voltar à busca</Link>
            </p>
            <ErrorNotice error={detail.error} />
          </section>
        ))}
      {list && (
        <section className={styles.card}>
          <SearchForm params={params} />
          {list.ok ? (
            <Results
              params={params}
              ncm={params.kind === "ncm" ? (list.data as NcmRow[]) : null}
              nbs={params.kind === "nbs" ? (list.data as NbsRow[]) : null}
            />
          ) : (
            <ErrorNotice error={list.error} />
          )}
        </section>
      )}
    </>
  );
}
