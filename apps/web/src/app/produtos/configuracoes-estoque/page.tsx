import type { Metadata } from "next";
import Form from "next/form";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { activeTab, type TabItem, Tabs } from "../../shell/tabs";
import { AverageCalculator } from "../curva-abc/calculadora/average-ui";
import type { CoverageList, MinMaxSettings } from "../curva-abc/calculadora/minmax-logic";
import { MinMaxCalculator } from "../curva-abc/calculadora/minmax-ui";
import { AbcCalculator } from "../curva-abc/calculadora/ui";
import { CURVES, type Curve, DAY_MODES, dayText, decimal, rangeText, WEEK_FIELDS, weekdayText } from "../curva-abc/format";
import {
  CalendarForm,
  CategoryRuleForm,
  type CategoryRuleRow,
  HolidayForm,
  ProductAbcSettingsForm,
  type ProductAbcSettingRow,
  RecalculateProductsButton,
  RemoveCategoryRuleButton,
  RemoveHolidayButton,
} from "../curva-abc/ui";
import type { ProductStructure } from "../ui";
import { DemandCutForm } from "./demand-ui";
import { categoryChoices, type ShelfList } from "./shelf-logic";
import { ShelfTable } from "./shelf-ui";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Configurações de estoque · Suri" };

interface AbcProduct {
  product_id: string;
  code: string;
  name: string;
  category: string | null;
  curve: Curve;
  quantity: string;
  working_days: string;
  monthly_average: string;
  calculated_at: string;
  minimum: number;
  maximum: number;
  financing: number;
  facing: number;
  locked: boolean;
  stock: string;
}

interface HolidayRow {
  id: string | null;
  holiday_on: string;
  name: string;
  branch_id: string | null;
  branch_name: string | null;
  is_national: boolean;
  can_manage: boolean;
}

type Search = Promise<{ filial?: string; aba?: string | string[]; curva?: string; q?: string; ano?: string; categoria?: string; preenchidos?: string }>;

const PATH = "/produtos/configuracoes-estoque";
const TABS: TabItem[] = [
  { id: "curva", label: "Curva ABC" },
  { id: "expediente", label: "Expediente e feriados" },
  { id: "demanda", label: "Demanda" },
  { id: "minmax", label: "Mínimo e máximo" },
  { id: "prateleira", label: "Faceamento e financiamento" },
];

const when = (value: string | null) =>
  value ? new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" }) : "ainda não";

export default function StockSettingsPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as configurações de estoque...</p>}>
        <StockSettingsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function StockSettingsContent({ searchParams }: { searchParams: Search }) {
  const user = await requireUser(PATH);
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as configurações de estoque...</p>}>
      <StockSettingsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function StockSettingsData({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  if (!can(user, "products.view")) {
    return (
      <>
        <h1>Configurações de estoque</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver produtos.</p>
        </section>
      </>
    );
  }
  const query = await searchParams;
  const settings = await apiFetch<ProductAbcSettingRow[]>("/admin/product-abc/settings");
  if (!settings.ok) redirectIfNeeded(settings.error, PATH);
  const branches = settings.ok ? settings.data : [];
  const selected = branches.find((row) => row.branch_id === query.filial) ?? branches[0];
  const tab = activeTab(TABS, query.aba);

  return (
    <>
      <h1>Configurações de estoque</h1>
      {!settings.ok && <ErrorNotice error={settings.error} />}
      {settings.ok && !selected && (
        <section className={styles.card}>
          <p>Você ainda não tem nenhuma filial para ver.</p>
        </section>
      )}
      {selected && branches.length > 1 && (
        <form action={PATH} className={styles.inline}>
          {tab !== TABS[0].id && <input type="hidden" name="aba" value={tab} />}
          <label>
            Filial
            <select key={selected.branch_id} name="filial" defaultValue={selected.branch_id}>
              {branches.map((row) => (
                <option key={row.branch_id} value={row.branch_id}>
                  {row.branch_name}
                </option>
              ))}
            </select>
          </label>
          <button type="submit">Ver</button>
        </form>
      )}
      {selected && (
        <Tabs base={PATH} items={TABS} active={tab} keep={{ filial: selected.branch_id }}>
          {tab === "curva" && <CurveTab selected={selected} curva={query.curva} q={query.q} />}
          {tab === "expediente" && <CalendarTab selected={selected} ano={query.ano} />}
          {tab === "demanda" && <DemandTab selected={selected} />}
          {tab === "minmax" && <MinMaxTab selected={selected} />}
          {tab === "prateleira" && (
            <ShelfTab selected={selected} userId={user.userId} q={query.q} categoria={query.categoria} filled={query.preenchidos === "1"} />
          )}
        </Tabs>
      )}
    </>
  );
}

const linkFor = (selected: ProductAbcSettingRow) => (extra: Record<string, string>) =>
  `${PATH}?${new URLSearchParams({ filial: selected.branch_id, ...extra }).toString()}`;

/** Faixas, recálculo, exceções por subcategoria, os produtos de cada curva e a simulação. */
async function CurveTab({ selected, curva, q }: { selected: ProductAbcSettingRow; curva?: string; q?: string }) {
  const curve: Curve = CURVES.find((value) => value === curva) ?? "A";
  const params = new URLSearchParams({ branch: selected.branch_id, curve });
  if (q?.trim()) params.set("q", q.trim());
  const [products, rules] = await Promise.all([
    apiFetch<AbcProduct[]>(`/admin/product-abc/products?${params.toString()}`),
    apiFetch<CategoryRuleRow[]>(`/admin/product-abc/category-rules?branch=${encodeURIComponent(selected.branch_id)}`),
  ]);
  const exceptions = rules.ok ? rules.data.filter((row) => row.a_min !== null) : [];
  const hrefFor = linkFor(selected);
  return (
    <>
      <p className={styles.hint}>
        Classifica cada produto pela quantidade vendida na filial no período, que termina sempre ontem. Entram as vendas do
        caixa e as importadas do sistema anterior; as canceladas ficam de fora e as devoluções são descontadas. A quantidade
        é dividida pelos dias úteis da filial (dia de meio período vale meio dia; dia fechado não conta) e multiplicada por
        30: é a média mensal, que decide a curva. Produto sem venda no período fica sem curva.
      </p>
      <section className={styles.card}>
        <h2>{selected.branch_name}</h2>
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Curva</th>
                <th>Média mensal vendida</th>
                <th>Produtos</th>
                <th>Recalcula a cada</th>
                <th>Último recálculo</th>
              </tr>
            </thead>
            <tbody>
              {CURVES.map((name, index) => {
                const key = name.toLowerCase() as "a" | "b" | "c" | "d";
                const above = index === 0 ? null : selected[`${CURVES[index - 1].toLowerCase() as "a" | "b" | "c"}_min`];
                const days = selected[`${key}_interval_days`];
                return (
                  <tr key={name}>
                    <td>
                      <Link href={hrefFor({ curva: name })}>{name}</Link>
                    </td>
                    <td>{rangeText(selected[`${key}_min`], above)}</td>
                    <td>{selected[`${key}_count`]}</td>
                    <td>
                      {days} {days === 1 ? "dia" : "dias"}
                    </td>
                    <td>{when(selected[`${key}_ran_at`])}</td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        <p className={styles.hint}>
          Período de agora: {selected.period_days} dias, de {dayText(selected.period_from)} a {dayText(selected.period_to)}, com{" "}
          <strong>{decimal(selected.working_days, 1)} dias úteis</strong>.
        </p>
        {selected.can_manage && (
          <>
            <RecalculateProductsButton branchId={selected.branch_id} />
            <details className={styles.reason}>
              <summary>Trocar os parâmetros</summary>
              <ProductAbcSettingsForm key={selected.branch_id} row={selected} />
            </details>
          </>
        )}
      </section>

      <section className={styles.card}>
        <h2>Exceções por subcategoria</h2>
        <p className={styles.hint}>
          Uma subcategoria pode ter as suas próprias faixas nesta filial; as outras usam as da filial.
        </p>
        {!rules.ok && <ErrorNotice error={rules.error} />}
        {rules.ok && exceptions.length === 0 && <p className={styles.hint}>Nenhuma exceção: todas usam as faixas da filial.</p>}
        {exceptions.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Subcategoria</th>
                  <th>A a partir de</th>
                  <th>B a partir de</th>
                  <th>C a partir de</th>
                  <th>D a partir de</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                {exceptions.map((row) => (
                  <tr key={row.category_id}>
                    <td>{row.path}</td>
                    <td>{decimal(row.a_min ?? "")}</td>
                    <td>{decimal(row.b_min ?? "")}</td>
                    <td>{decimal(row.c_min ?? "")}</td>
                    <td>{decimal(row.d_min ?? "")}</td>
                    <td>
                      {selected.can_manage && (
                        <RemoveCategoryRuleButton branchId={selected.branch_id} categoryId={row.category_id} name={row.category_name} />
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {selected.can_manage && rules.ok && rules.data.length > 0 && (
          <details className={styles.reason}>
            <summary>Incluir ou trocar uma exceção</summary>
            <CategoryRuleForm key={selected.branch_id} branchId={selected.branch_id} options={rules.data} defaults={selected} />
          </details>
        )}
        {selected.can_manage && rules.ok && rules.data.length === 0 && (
          <p className={styles.hint}>
            Ainda não há subcategorias. Cadastre em <Link href="/produtos/estrutura">Estrutura</Link>.
          </p>
        )}
      </section>

      <section className={styles.card}>
        <h2>Produtos da curva {curve}</h2>
        <form action={PATH} className={styles.inline}>
          <input type="hidden" name="filial" value={selected.branch_id} />
          <label>
            Curva
            <select name="curva" defaultValue={curve}>
              {CURVES.map((name) => (
                <option key={name} value={name}>
                  {name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Buscar
            <input name="q" type="search" maxLength={100} defaultValue={q ?? ""} placeholder="Nome, código ou código de barras" />
          </label>
          <button type="submit">Ver</button>
        </form>
        {!products.ok && <ErrorNotice error={products.error} />}
        {products.ok && products.data.length === 0 && <p className={styles.hint}>Nenhum produto nesta curva.</p>}
        {products.ok && products.data.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Código</th>
                  <th>Produto</th>
                  <th>Subcategoria</th>
                  <th>Vendido no período</th>
                  <th>Dias úteis</th>
                  <th>Média mensal</th>
                  <th>Mínimo</th>
                  <th>Máximo</th>
                  <th>Faceamento</th>
                  <th>Financiamento</th>
                  <th>Estoque</th>
                  <th>Calculado em</th>
                </tr>
              </thead>
              <tbody>
                {products.data.map((row) => (
                  <tr key={row.product_id}>
                    <td>{row.code}</td>
                    <td>
                      <Link href={`/produtos/${row.product_id}?aba=estoque`}>{row.name}</Link>
                    </td>
                    <td>{row.category ?? ""}</td>
                    <td>{decimal(row.quantity, 3)}</td>
                    <td>{decimal(row.working_days, 1)}</td>
                    <td>{decimal(row.monthly_average)}</td>
                    <td>{`${row.minimum}${row.locked ? " (travado)" : ""}`}</td>
                    <td>{row.maximum}</td>
                    <td>{row.facing}</td>
                    <td>{row.financing}</td>
                    <td>{decimal(row.stock, 3)}</td>
                    <td>{when(row.calculated_at)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {products.ok && products.data.length === 500 && <p className={styles.hint}>Mostrando os 500 de maior média.</p>}
      </section>

      {selected.can_manage && (
        <details className={styles.reason}>
          <summary>Simular a curva com outros parâmetros (não grava nada)</summary>
          {/* O período da filial termina ontem (horário de Brasília): é o último dia que a conta aceita. */}
          <AbcCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} />
        </details>
      )}
    </>
  );
}

/** Como a filial abre em cada dia da semana e os feriados do ano: decidem os dias úteis de todas as contas. */
async function CalendarTab({ selected, ano }: { selected: ProductAbcSettingRow; ano?: string }) {
  const thisYear = Number(new Date().toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" }).slice(0, 4));
  const year = ano && /^\d{4}$/.test(ano) && Math.abs(Number(ano) - thisYear) <= 5 ? Number(ano) : thisYear;
  const holidays = await apiFetch<HolidayRow[]>(`/admin/product-abc/holidays?year=${year}`);
  const branchHolidays = holidays.ok ? holidays.data.filter((row) => row.branch_id === null || row.branch_id === selected.branch_id) : [];
  const modeLabel = (value: string) => DAY_MODES.find((mode) => mode.value === value)?.label ?? value;
  const hrefFor = linkFor(selected);
  return (
    <>
      <section className={styles.card}>
        <h2>Expediente e feriados</h2>
        <p className={styles.hint}>
          Diga como a filial abre em cada dia da semana e nos feriados. No feriado vale o menor expediente entre o do dia
          da semana e o de feriado (domingo fechado continua fechado).
        </p>
        {selected.can_manage ? (
          <CalendarForm key={selected.branch_id} row={selected} />
        ) : (
          <ul className={styles.bullets}>
            {WEEK_FIELDS.map(({ field, label }) => (
              <li key={field}>
                {label}: {modeLabel(selected.calendar[field] ?? "full")}
              </li>
            ))}
          </ul>
        )}
        <details className={styles.reason} open>
          <summary>
            Feriados de {year} ({branchHolidays.length})
          </summary>
          <p className={styles.hint}>
            Os feriados nacionais já são contados. Inclua os estaduais e municipais.{" "}
            <Link href={hrefFor({ aba: "expediente", ano: String(year - 1) })}>{year - 1}</Link> ·{" "}
            <Link href={hrefFor({ aba: "expediente", ano: String(year + 1) })}>{year + 1}</Link>
          </p>
          {!holidays.ok && <ErrorNotice error={holidays.error} />}
          {branchHolidays.length > 0 && (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Dia</th>
                    <th>Feriado</th>
                    <th>Vale para</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  {branchHolidays.map((row) => (
                    <tr key={row.id ?? row.holiday_on}>
                      <td>
                        {dayText(row.holiday_on)} <small>({weekdayText(row.holiday_on)})</small>
                      </td>
                      <td>{row.name}</td>
                      <td>{row.is_national ? "Nacional" : (row.branch_name ?? "Todas as filiais")}</td>
                      <td>{row.id && row.can_manage && <RemoveHolidayButton id={row.id} name={row.name} />}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {selected.can_manage && <HolidayForm branchId={selected.branch_id} branchName={selected.branch_name} year={year} />}
        </details>
      </section>
    </>
  );
}

const NoManage = () => (
  <section className={styles.card}>
    <p>Esta parte é para quem configura a curva ABC de produtos. Peça essa permissão ao administrador.</p>
  </section>
);

/** Média mensal limpa: o corte das vendas atípicas que vale na gravação e a simulação produto a produto. */
async function DemandTab({ selected }: { selected: ProductAbcSettingRow }) {
  if (!selected.can_manage) return <NoManage />;
  const saved = await apiFetch<MinMaxSettings>(`/admin/product-abc/minmax-settings/${selected.branch_id}`);
  if (!saved.ok) redirectIfNeeded(saved.error, PATH);
  return (
    <>
      {saved.ok ? <DemandCutForm key={selected.branch_id} branchId={selected.branch_id} branchName={selected.branch_name} saved={saved.data} /> : <ErrorNotice error={saved.error} />}
      <details className={styles.reason}>
        <summary>Simular a média mensal dos produtos (não grava nada)</summary>
        <AverageCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} />
      </details>
    </>
  );
}

/** Dias de cobertura, conferência e gravação do mínimo e máximo, e a simulação. */
async function MinMaxTab({ selected }: { selected: ProductAbcSettingRow }) {
  if (!selected.can_manage) return <NoManage />;
  const [coverage, saved] = await Promise.all([
    apiFetch<CoverageList>(`/admin/product-abc/coverage/${selected.branch_id}`),
    apiFetch<MinMaxSettings>(`/admin/product-abc/minmax-settings/${selected.branch_id}`),
  ]);
  if (!coverage.ok) redirectIfNeeded(coverage.error, PATH);
  if (!saved.ok) redirectIfNeeded(saved.error, PATH);
  if (!coverage.ok) return <ErrorNotice error={coverage.error} />;
  if (!saved.ok) return <ErrorNotice error={saved.error} />;
  return (
    <MinMaxCalculator key={selected.branch_id} setting={selected} yesterday={selected.period_to.slice(0, 10)} coverage={coverage.data} saved={saved.data} />
  );
}

/** Faceamento e financiamento de vários produtos de uma vez. */
async function ShelfTab({ selected, userId, q, categoria, filled }: { selected: ProductAbcSettingRow; userId: string; q?: string; categoria?: string; filled: boolean }) {
  const structure = await apiFetch<ProductStructure>("/admin/product-structure");
  const choices = structure.ok ? categoryChoices(structure.data.categories) : [];
  const category = choices.some((row) => row.id === categoria) ? (categoria as string) : "";
  const params = new URLSearchParams();
  if (q?.trim()) params.set("q", q.trim());
  if (category) params.set("category", category);
  if (filled) params.set("filled", "1");
  const list = await apiFetch<ShelfList>(`/admin/product-abc/stock-shelf/${selected.branch_id}?${params.toString()}`, { timeoutMs: 30_000 });
  if (!list.ok) redirectIfNeeded(list.error, PATH);
  return (
    <>
      <section className={styles.card}>
        <h2>Faceamento e financiamento de {selected.branch_name}</h2>
        <p className={styles.hint}>
          Faceamento é a quantidade para a prateleira não ficar vazia; financiamento, a que você quer ter pela condição do fornecedor. Todo produto
          começa em zero. Na sugestão de compra vale o maior entre mínimo, máximo, faceamento e financiamento.
        </p>
        {/* Navega sem recarregar: o que já foi digitado na lista continua lá. */}
        <Form action={PATH} className={styles.inline}>
          <input type="hidden" name="filial" value={selected.branch_id} />
          <input type="hidden" name="aba" value="prateleira" />
          <label>
            Buscar
            <input key={q ?? ""} name="q" type="search" maxLength={100} defaultValue={q ?? ""} placeholder="Nome, código ou código de barras" />
          </label>
          <label>
            Departamento, categoria ou subcategoria
            <select key={category} name="categoria" defaultValue={category}>
              <option value="">Todos</option>
              {choices.map((row) => (
                <option key={row.id} value={row.id}>
                  {row.label}
                </option>
              ))}
            </select>
          </label>
          <label className={styles.check}>
            <input key={String(filled)} type="checkbox" name="preenchidos" value="1" defaultChecked={filled} />
            Só os que têm faceamento ou financiamento
          </label>
          <button type="submit">Ver</button>
        </Form>
      </section>
      {!list.ok && <ErrorNotice error={list.error} />}
      {list.ok && <ShelfTable key={selected.branch_id} branchId={selected.branch_id} userId={userId} list={list.data} view={params.toString()} />}
    </>
  );
}
