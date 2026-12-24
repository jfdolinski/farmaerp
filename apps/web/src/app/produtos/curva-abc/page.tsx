import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { CURVES, type Curve, DAY_MODES, dayText, decimal, rangeText, WEEK_FIELDS, weekdayText } from "./format";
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
} from "./ui";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Curva ABC de produtos · Suri" };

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

type Search = Promise<{ filial?: string; curva?: string; q?: string; ano?: string }>;

const when = (value: string | null) =>
  value ? new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" }) : "ainda não";

export default function ProductAbcPage({ searchParams }: { searchParams: Search }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a curva ABC...</p>}>
        <ProductAbcContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ProductAbcContent({ searchParams }: { searchParams: Search }) {
  const user = await requireUser("/produtos/curva-abc");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a curva ABC...</p>}>
      <ProductAbcData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ProductAbcData({ searchParams, user }: { searchParams: Search; user: CurrentUser }) {
  if (!can(user, "products.view")) {
    return (
      <>
        <h1>Curva ABC de produtos</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver produtos.</p>
        </section>
      </>
    );
  }
  const { filial, curva, q, ano } = await searchParams;
  const settings = await apiFetch<ProductAbcSettingRow[]>("/admin/product-abc/settings");
  if (!settings.ok) redirectIfNeeded(settings.error, "/produtos/curva-abc");
  const branches = settings.ok ? settings.data : [];
  const selected = branches.find((row) => row.branch_id === filial) ?? branches[0];
  const curve: Curve = CURVES.find((value) => value === curva) ?? "A";
  const thisYear = Number(new Date().toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" }).slice(0, 4));
  const year = ano && /^\d{4}$/.test(ano) && Math.abs(Number(ano) - thisYear) <= 5 ? Number(ano) : thisYear;
  const params = new URLSearchParams({ branch: selected?.branch_id ?? "", curve });
  if (q?.trim()) params.set("q", q.trim());
  const [products, rules, holidays] = selected
    ? await Promise.all([
        apiFetch<AbcProduct[]>(`/admin/product-abc/products?${params.toString()}`),
        apiFetch<CategoryRuleRow[]>(`/admin/product-abc/category-rules?branch=${encodeURIComponent(selected.branch_id)}`),
        apiFetch<HolidayRow[]>(`/admin/product-abc/holidays?year=${year}`),
      ])
    : [null, null, null];
  const exceptions = rules?.ok ? rules.data.filter((row) => row.a_min !== null) : [];
  const branchHolidays = holidays?.ok
    ? holidays.data.filter((row) => row.branch_id === null || row.branch_id === selected?.branch_id)
    : [];
  const modeLabel = (value: string) => DAY_MODES.find((mode) => mode.value === value)?.label ?? value;
  const hrefFor = (extra: Record<string, string>) =>
    `/produtos/curva-abc?${new URLSearchParams({ filial: selected?.branch_id ?? "", ...extra }).toString()}`;

  return (
    <>
      <div className={styles.header}>
        <h1>Curva ABC de produtos</h1>
        <div className={styles.inline}>
          {selected?.can_manage && <Link href={`/produtos/curva-abc/calculadora?filial=${selected.branch_id}`}>Calculadora</Link>}
          <Link href="/produtos">Voltar para produtos</Link>
        </div>
      </div>
      <p className={styles.hint}>
        Classifica cada produto pela quantidade vendida na filial no período, que termina sempre ontem. Entram as vendas do
        caixa e as importadas do sistema anterior; as canceladas ficam de fora e as devoluções são descontadas. A quantidade
        é dividida pelos dias úteis da filial (dia de meio período vale meio dia; dia fechado não conta) e multiplicada por
        30: é a média mensal, que decide a curva. Produto sem venda no período fica sem curva.
      </p>
      {!settings.ok && <ErrorNotice error={settings.error} />}
      {branches.length > 1 && (
        <form action="/produtos/curva-abc" className={styles.inline}>
          <label>
            Filial
            <select name="filial" defaultValue={selected?.branch_id}>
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
        <>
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
            <details className={styles.reason}>
              <summary>
                Feriados de {year} ({branchHolidays.length})
              </summary>
              <p className={styles.hint}>
                Os feriados nacionais já são contados. Inclua os estaduais e municipais.{" "}
                <Link href={hrefFor({ ano: String(year - 1) })}>{year - 1}</Link> ·{" "}
                <Link href={hrefFor({ ano: String(year + 1) })}>{year + 1}</Link>
              </p>
              {holidays && !holidays.ok && <ErrorNotice error={holidays.error} />}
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

          <section className={styles.card}>
            <h2>Exceções por subcategoria</h2>
            <p className={styles.hint}>
              Uma subcategoria pode ter as suas próprias faixas nesta filial; as outras usam as da filial.
            </p>
            {rules && !rules.ok && <ErrorNotice error={rules.error} />}
            {rules?.ok && exceptions.length === 0 && <p className={styles.hint}>Nenhuma exceção: todas usam as faixas da filial.</p>}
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
            {selected.can_manage && rules?.ok && rules.data.length > 0 && (
              <details className={styles.reason}>
                <summary>Incluir ou trocar uma exceção</summary>
                <CategoryRuleForm key={selected.branch_id} branchId={selected.branch_id} options={rules.data} defaults={selected} />
              </details>
            )}
            {selected.can_manage && rules?.ok && rules.data.length === 0 && (
              <p className={styles.hint}>
                Ainda não há subcategorias. Cadastre em <Link href="/produtos/estrutura">Estrutura</Link>.
              </p>
            )}
          </section>

          <section className={styles.card}>
            <h2>Produtos da curva {curve}</h2>
            <form action="/produtos/curva-abc" className={styles.inline}>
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
            {products && !products.ok && <ErrorNotice error={products.error} />}
            {products?.ok && products.data.length === 0 && <p className={styles.hint}>Nenhum produto nesta curva.</p>}
            {products?.ok && products.data.length > 0 && (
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
            {products?.ok && products.data.length === 500 && <p className={styles.hint}>Mostrando os 500 de maior média.</p>}
          </section>
        </>
      )}
    </>
  );
}
