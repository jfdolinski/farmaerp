import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { LEVELS } from "../regras/format";
import type { CategoryOption, GroupOption, NamedOption } from "../regras/ui";
import { brasiliaDay, DISCOUNT_KINDS, DiscountPage, STACKING_LABELS, STATUS_FILTERS } from "./format";
import { DiscountGrid } from "./grade";
import { type CouponList, reportPeriod } from "./coupons";
import { CouponPanel } from "./coupon-panel";
import { dvaMonth, type DvaPanelData } from "./dva";
import { DvaPanel } from "./dva-panel";
import { CashbackPolicy, CashbackPolicyForm } from "../cashback/ui";
import { CreateDiscountForm, CustomerGroupForm, SimulatorForm } from "./ui";
import { PromotionImportForm } from "./importar/ui";
import styles from "../terminais/page.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Descontos · Suri" };

type Param = string | string[] | undefined;
type SearchParams = Promise<Record<string, Param>>;

/** Filtros da grade no endereço (em português, como aparecem para quem compartilha o link). */
const FILTER_FIELDS = [
  "busca", "fabricante", "agrupamento", "ncm", "tipo", "acumulo", "nivel", "filial", "situacao",
  "inicioDe", "inicioAte", "fimDe", "fimAte",
] as const;
type FilterField = (typeof FILTER_FIELDS)[number];
type Filters = Record<FilterField, string>;

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const isDate = (field: FilterField) => field === "inicioDe" || field === "inicioAte" || field === "fimDe" || field === "fimAte";

function readFilters(params: Record<string, Param>): Filters {
  const filters = {} as Filters;
  for (const field of FILTER_FIELDS) {
    const raw = params[field];
    const value = typeof raw === "string" ? raw.trim().slice(0, 100) : "";
    filters[field] = isDate(field) && !DAY.test(value) ? "" : value;
  }
  // Endereço antigo: "mostrar encerrados e vencidos".
  if (!filters.situacao && params.historico === "1") filters.situacao = "all";
  return filters;
}

/** Os dias valem inteiros, no fuso da operação. */
function apiQuery(filters: Filters, page: number): string {
  const query = new URLSearchParams();
  const set = (name: string, value: string) => value && query.set(name, value);
  set("query", filters.busca);
  set("manufacturer", filters.fabricante);
  set("grouping", filters.agrupamento);
  set("ncm", filters.ncm);
  set("kind", filters.tipo);
  set("stacking", filters.acumulo);
  set("level", filters.nivel);
  set("branch", filters.filial);
  set("status", filters.situacao);
  set("startFrom", filters.inicioDe && `${filters.inicioDe}T00:00:00.000-03:00`);
  set("startTo", filters.inicioAte && `${filters.inicioAte}T23:59:59.999-03:00`);
  set("endFrom", filters.fimDe && `${filters.fimDe}T00:00:00.000-03:00`);
  set("endTo", filters.fimAte && `${filters.fimAte}T23:59:59.999-03:00`);
  if (page > 1) query.set("page", String(page));
  return query.toString();
}

function pageHref(filters: Filters, page: number): string {
  const query = new URLSearchParams();
  for (const field of FILTER_FIELDS) if (filters[field]) query.set(field, filters[field]);
  if (page > 1) query.set("pagina", String(page));
  const text = query.toString();
  return text ? `/descontos?${text}` : "/descontos";
}

export default function DiscountsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando os descontos...</p>}>
        <DiscountsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function DiscountsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/descontos");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando os descontos...</p>}>
      <DiscountsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function DiscountsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canManage = can(user, "rules.manage");
  const canGroups = can(user, "customers.manage");
  if (!can(user, "rules.view") && !canManage) {
    return (
      <>
        <h1>Descontos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os descontos.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const filters = readFilters(params);
  const filtering = FILTER_FIELDS.some((field) => filters[field] !== "");
  const pageNumber = typeof params.pagina === "string" && /^\d{1,5}$/.test(params.pagina) ? Math.max(1, Number(params.pagina)) : 1;
  const tabs: TabItem[] = [
    { id: "descontos", label: "Descontos" },
    { id: "cupons", label: "Cupons" },
    { id: "dva", label: "DVA" },
    ...(canManage ? [{ id: "importar", label: "Importar promoções" }] : []),
    { id: "simulador", label: "Simulador" },
    { id: "cashback", label: "Cashback" },
    { id: "grupos", label: "Grupos de clientes" },
  ];
  const tab = activeTab(tabs, typeof params.aba === "string" ? params.aba : undefined);
  const onList = tab === "descontos";
  const onCoupons = tab === "cupons";
  const onDva = tab === "dva";
  const now = new Date();
  const param = (name: string) => (typeof params[name] === "string" ? params[name].trim() : "");
  const couponPeriod = reportPeriod(param("de"), param("ate"), now);
  const couponBranch = /^[0-9a-f-]{36}$/.test(param("loja")) ? param("loja") : "";
  const month = dvaMonth(param("mes"), brasiliaDay(now));
  const [rules, options, structure, branches, customerGroups, agreements, cashback, coupons, oldCoupons, dva] = await Promise.all([
    onList ? apiFetch<DiscountPage>(`/admin/discount-rules/page?${apiQuery(filters, pageNumber)}`) : null,
    onList && canManage ? apiFetch<{ manufacturers: NamedOption[] }>("/admin/rule-options") : null,
    (onList || onCoupons) && canManage
      ? apiFetch<{ categories: CategoryOption[]; groups: GroupOption[] }>("/admin/product-structure")
      : null,
    onList || onCoupons || onDva || tab === "simulador" || tab === "importar" ? apiFetch<NamedOption[]>("/admin/branches") : null,
    (onList && canManage) || tab === "grupos" ? apiFetch<NamedOption[]>("/admin/customer-groups") : null,
    (onList && canManage) || tab === "simulador" ? apiFetch<NamedOption[]>("/admin/agreements") : null,
    tab === "cashback" ? apiFetch<CashbackPolicy>("/admin/cashback-policy") : null,
    onCoupons
      ? apiFetch<CouponList>(`/admin/coupons?from=${couponPeriod.from}&to=${couponPeriod.to}${couponBranch ? `&branch=${couponBranch}` : ""}`)
      : null,
    onCoupons ? apiFetch<DiscountPage>("/admin/discount-rules/page?kind=coupon") : null,
    onDva ? apiFetch<DvaPanelData>(`/admin/dva?month=${month}${couponBranch ? `&branch=${couponBranch}` : ""}`) : null,
  ]);
  // Sessão vencida ou senha a trocar levam para fora, qualquer que seja a aba aberta.
  const first = rules ?? coupons ?? dva ?? branches ?? cashback ?? customerGroups;
  if (first && !first.ok) redirectIfNeeded(first.error, "/descontos");
  const branchList = branches?.ok ? branches.data : [];
  const agreementList = agreements?.ok ? agreements.data.map((item) => ({ id: item.id, name: item.name })) : [];
  const groupList = customerGroups?.ok ? customerGroups.data : [];

  return (
    <>
      <h1>Descontos</h1>
      <Tabs base="/descontos" items={tabs} active={tab}>
        {tab === "descontos" && rules && (
          <>
            <section className={styles.card}>
              <p className={styles.hint}>
                Descontos automáticos do caixa. Os acumuláveis se somam; entre os exclusivos vale o de maior desconto, e
                ele só fica quando dá mais que a soma dos acumuláveis. O desconto nunca passa do valor do item. O
                desconto manual do caixa (com o limite do operador e a liberação do supervisor) continua por cima
                destes.
              </p>
            </section>

            {canManage && (
              <NewEntry label="Novo desconto">
                <section className={styles.card}>
                  <h2>Novo desconto</h2>
                  <CreateDiscountForm
                    manufacturers={options?.ok ? options.data.manufacturers : []}
                    categories={structure?.ok ? structure.data.categories : []}
                    groups={structure?.ok ? structure.data.groups : []}
                    branches={branchList}
                    customerGroups={groupList}
                    agreements={agreementList}
                  />
                </section>
              </NewEntry>
            )}

            <section className={styles.card}>
              <h2>Descontos cadastrados</h2>
              <form action="/descontos" className={styles.inline}>
                <label>
                  Buscar
                  <input
                    name="busca"
                    type="search"
                    size={34}
                    maxLength={100}
                    defaultValue={filters.busca}
                    placeholder="Desconto, produto, código ou código de barras"
                  />
                </label>
                <label>
                  Fabricante
                  <input name="fabricante" maxLength={100} defaultValue={filters.fabricante} />
                </label>
                <label>
                  Agrupamento
                  <input
                    name="agrupamento"
                    maxLength={100}
                    defaultValue={filters.agrupamento}
                    placeholder="Departamento, categoria ou subcategoria"
                  />
                </label>
                <label>
                  NCM
                  <input name="ncm" size={10} maxLength={10} inputMode="numeric" defaultValue={filters.ncm} placeholder="Começa com" />
                </label>
                <label>
                  Tipo
                  <select name="tipo" defaultValue={filters.tipo}>
                    <option value="">Todos</option>
                    {DISCOUNT_KINDS.map((kind) => (
                      <option key={kind.code} value={kind.code}>
                        {kind.label}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  Acúmulo
                  <select name="acumulo" defaultValue={filters.acumulo}>
                    <option value="">Todos</option>
                    {Object.entries(STACKING_LABELS).map(([value, label]) => (
                      <option key={value} value={value}>
                        {label}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  Vale para
                  <select name="nivel" defaultValue={filters.nivel}>
                    <option value="">Todos</option>
                    {LEVELS.map((level) => (
                      <option key={level.code} value={level.code}>
                        {level.code === "store_default" ? "Todos os produtos" : level.label}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  Filial
                  <select name="filial" defaultValue={filters.filial}>
                    <option value="">Todas</option>
                    <option value="network">Rede inteira</option>
                    {branchList.map((branch) => (
                      <option key={branch.id} value={branch.id}>
                        {branch.name}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  Situação
                  <select name="situacao" defaultValue={filters.situacao}>
                    {STATUS_FILTERS.map((option) => (
                      <option key={option.value} value={option.value}>
                        {option.label}
                      </option>
                    ))}
                  </select>
                </label>
                <label>
                  Início de
                  <input name="inicioDe" type="date" defaultValue={filters.inicioDe} />
                </label>
                <label>
                  Início até
                  <input name="inicioAte" type="date" defaultValue={filters.inicioAte} />
                </label>
                <label>
                  Fim de
                  <input name="fimDe" type="date" defaultValue={filters.fimDe} />
                </label>
                <label>
                  Fim até
                  <input name="fimAte" type="date" defaultValue={filters.fimAte} />
                </label>
                <button type="submit">Filtrar</button>
                {filtering && <Link href="/descontos">Limpar filtros</Link>}
              </form>
              {!rules.ok && <ErrorNotice error={rules.error} />}
              {rules.ok && rules.data.total === 0 && (
                <p className={styles.hint}>
                  {filtering ? "Nenhum desconto com estes filtros." : "Nenhum desconto em vigor ou agendado."}
                </p>
              )}
              {rules.ok && rules.data.total > 0 && (
                <>
                  <p className={styles.hint}>
                    {rules.data.total === 1 ? "1 desconto" : `${rules.data.total.toLocaleString("pt-BR")} descontos`}
                    {rules.data.total > rules.data.page_size &&
                      ` · página ${rules.data.page} de ${Math.ceil(rules.data.total / rules.data.page_size)}`}
                  </p>
                  {rules.data.rows.length === 0 ? (
                    <p className={styles.hint}>
                      Esta página não tem mais descontos. <Link href={pageHref(filters, 1)}>Voltar para a primeira</Link>.
                    </p>
                  ) : (
                    <DiscountGrid rows={rules.data.rows} canManage={canManage} userId={user.userId} resetKey={apiQuery(filters, pageNumber)} />
                  )}
                  {rules.data.total > rules.data.page_size && (
                    <div className={styles.nav}>
                      {rules.data.page > 1 && <Link href={pageHref(filters, rules.data.page - 1)}>‹ Anterior</Link>}
                      {rules.data.page * rules.data.page_size < rules.data.total && (
                        <Link href={pageHref(filters, rules.data.page + 1)}>Próxima ›</Link>
                      )}
                    </div>
                  )}
                </>
              )}
            </section>
          </>
        )}

        {onCoupons && coupons && !coupons.ok && <ErrorNotice error={coupons.error} />}
        {onCoupons && coupons?.ok && (
          <CouponPanel
            list={coupons.data}
            old={oldCoupons?.ok ? oldCoupons.data.rows : []}
            period={couponPeriod}
            branch={couponBranch}
            branches={branchList}
            departments={structure?.ok ? structure.data.categories.filter((item) => item.level === 1).map((item) => ({ id: item.id, name: item.name })) : []}
            canManage={canManage}
            today={brasiliaDay(now)}
          />
        )}

        {dva && !dva.ok && <ErrorNotice error={dva.error} />}
        {dva?.ok && <DvaPanel data={dva.data} month={month} branch={couponBranch} branches={branchList} />}

        {tab === "importar" && canManage && (
          <section className={styles.card}>
            <h2>Importar promoções</h2>
            <p className={styles.hint}>
              Envie a planilha (.csv) com as colunas codigo_barras, nome_produto, vlr_promocao, data_inicio e data_final.
              O produto é achado pelo código de barras e o nome serve só para conferência. O caixa cobra o valor da
              promoção do primeiro ao último dia, inteiros. A promoção não soma com outros descontos (vale o maior) e
              respeita o PMC e a margem mínima. Importar de novo o mesmo produto, com datas que se cruzam, troca a
              promoção anterior. As datas vão em dd/mm/aaaa. <a href="/descontos/importar/modelo">Baixar o modelo</a>.
            </p>
            <PromotionImportForm branches={branchList} />
          </section>
        )}

        {tab === "simulador" && (
          <section className={styles.card}>
            <h2>Simulador</h2>
            <p className={styles.hint}>Monte uma venda de exemplo e veja quais descontos valem e por quê.</p>
            <SimulatorForm branches={branchList} agreements={agreementList} />
          </section>
        )}

        {tab === "cashback" && cashback && (
          <section className={styles.card}>
            <h2>Cashback</h2>
            <p className={styles.hint}>
              O percentual de cada produto vem das regras (tipo Cashback, em Regras). O cliente só ganha e usa com o
              consentimento de cashback, e só ganha sobre o que pagou sem cashback. O uso no caixa precisa de internet.
            </p>
            {cashback.ok ? <CashbackPolicyForm policy={cashback.data} /> : <ErrorNotice error={cashback.error} />}
          </section>
        )}

        {tab === "grupos" && (
          <section className={styles.card}>
            <h2>Grupos de clientes</h2>
            <p className={styles.hint}>
              Para o desconto por grupo (idosos, funcionários, clínicas...). O grupo de cada cliente fica na ficha dele,
              em Clientes.
            </p>
            {groupList.length === 0 && <p className={styles.hint}>Nenhum grupo ainda.</p>}
            {canGroups ? (
              <div className={styles.stack}>
                {groupList.map((group) => (
                  <CustomerGroupForm key={group.id} group={group} />
                ))}
                <CustomerGroupForm />
              </div>
            ) : (
              <ul className={styles.bullets}>
                {groupList.map((group) => (
                  <li key={group.id}>{group.name}</li>
                ))}
              </ul>
            )}
          </section>
        )}
      </Tabs>
    </>
  );
}
