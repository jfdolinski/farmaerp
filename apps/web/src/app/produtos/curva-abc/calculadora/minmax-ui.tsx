"use client";

import Link from "next/link";
import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../../error-notice";
import { DAY_MODES, dayText, decimal, WEEK_FIELDS } from "../format";
import type { ProductAbcSettingRow } from "../ui";
import { fillStockCoverage, previewStockMinMax, saveCoverageDefault, saveMinMaxSettings, saveStockCoverage, saveStockMinMax, simulateStockMinMax } from "./actions";
import { type AverageInput, averageInputProblem } from "./average-logic";
import {
  COVERAGE_FIELDS,
  type CoverageDays,
  type CoverageDraft,
  type CoverageList,
  daysText,
  DEFAULT_COVERAGE,
  changeSummary,
  draftOf,
  gapLines,
  type MinMaxChange,
  type MinMaxSettings,
  type MinMaxSimulation,
  type MinMaxStatus,
  minMaxSteps,
  parseCoverage,
  savedText,
  STATUS_LABELS,
  stockText,
} from "./minmax-logic";
import base from "../../../terminais/page.module.css";
import styles from "./calculator.module.css";
import { formatDecimalText, PLAIN } from "../../../shell/decimal-field";

function startingInput(setting: ProductAbcSettingRow, yesterday: string): AverageInput {
  return {
    periodDays: String(setting.period_days),
    endOn: yesterday,
    calendar: { ...setting.calendar },
    sensitivity: "3",
    floor: "10",
    minSales: "5",
    search: "",
    onlyAffected: false,
  };
}

const STATUS_CLASS: Record<MinMaxStatus, string> = {
  below: `${styles.status} ${styles.down}`,
  within: `${styles.status} ${styles.up}`,
  above: styles.status,
  no_curve: `${styles.status} ${styles.none}`,
  no_days: `${styles.status} ${styles.none}`,
};
const FILTERS: MinMaxStatus[] = ["below", "within", "above", "no_curve", "no_days"];
const DAY_HEADS = ["A mín", "A máx", "B mín", "B máx", "C mín", "C máx", "D mín", "D máx"];

interface Props {
  setting: ProductAbcSettingRow;
  yesterday: string;
  coverage: CoverageList;
  saved: MinMaxSettings;
}

const moment = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

export function MinMaxCalculator({ setting, yesterday, coverage, saved }: Props) {
  const [input, setInput] = useState<AverageInput>(() => startingInput(setting, yesterday));
  const [status, setStatus] = useState<MinMaxStatus | "">("");
  const [result, setResult] = useState<MinMaxSimulation | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [problem, setProblem] = useState<string | null>(null);
  const [selected, setSelected] = useState<string | null>(null);
  const [pending, startTransition] = useTransition();
  const [list, setList] = useState(coverage);

  const change = (patch: Partial<AverageInput>) => setInput((previous) => ({ ...previous, ...patch }));
  const simulate = (next: AverageInput, filter: MinMaxStatus | "") => {
    const found = averageInputProblem(next, yesterday);
    setProblem(found);
    if (found) return;
    startTransition(async () => {
      const response = await simulateStockMinMax(setting.branch_id, next, filter);
      if (response.ok) {
        setResult(response.data);
        setError(undefined);
        setSelected((current) => (response.data.products.some((row) => row.id === current) ? current : (response.data.products[0]?.id ?? null)));
      } else {
        setError(response.error);
      }
    });
  };
  const chosen = result?.products.find((row) => row.id === selected) ?? null;

  return (
    <>
      <GapsNotice branchId={setting.branch_id} branchName={setting.branch_name} gaps={saved.gaps} />

      <SaveSection setting={setting} saved={saved} onSaved={() => result && simulate(input, status)} />

      <CoverageEditor branchId={setting.branch_id} branchName={setting.branch_name} list={list} onChange={setList} />

      <details className={base.reason}>
        <summary>Simular o mínimo e o máximo com outros parâmetros (não grava nada)</summary>
      <section className={base.card}>
        <h2>Parâmetros da simulação</h2>
        <p className={base.hint}>
          Mínimo = média limpa por dia × dias de mínimo da curva; máximo = média limpa por dia × dias de máximo. A média
          limpa é a da aba Demanda (sem as vendas atípicas e sem os dias sem estoque) dividida por 30; a curva é a gravada em{" "}
          {setting.branch_name}; os dias vêm da subcategoria do produto, na tabela de dias de cobertura. A simulação não
          grava nada; para gravar nos produtos, use “Gravar mínimo e máximo”, no começo desta aba.
        </p>
        <form
          className={base.stack}
          onSubmit={(event) => {
            event.preventDefault();
            simulate(input, status);
          }}
        >
          <div className={styles.fields}>
            <label>
              Dias do período
              <input id="mm-period" inputMode="numeric" value={input.periodDays} onChange={(event) => change({ periodDays: event.target.value })} />
            </label>
            <label>
              Termina em
              <input id="mm-end" type="date" max={yesterday} value={input.endOn} onChange={(event) => change({ endOn: event.target.value })} />
            </label>
            <label>
              Sensibilidade (vezes o padrão)
              <input id="mm-sensitivity" inputMode="decimal" value={input.sensitivity} onChange={(event) => change({ sensitivity: event.target.value })} onBlur={() => change({ sensitivity: formatDecimalText(input.sensitivity, PLAIN) })} />
            </label>
            <label>
              Piso do limite (unidades)
              <input id="mm-floor" inputMode="numeric" value={input.floor} onChange={(event) => change({ floor: event.target.value })} />
            </label>
            <label>
              Vendas mínimas no período
              <input id="mm-min-sales" inputMode="numeric" value={input.minSales} onChange={(event) => change({ minSales: event.target.value })} />
            </label>
          </div>
          <div className={styles.fields}>
            {WEEK_FIELDS.map(({ field, label }) => (
              <label key={field}>
                {label}
                <select
                  id={`mm-${field}`}
                  value={input.calendar[field] ?? "full"}
                  onChange={(event) => change({ calendar: { ...input.calendar, [field]: event.target.value } })}
                >
                  {DAY_MODES.map((mode) => (
                    <option key={mode.value} value={mode.value}>
                      {mode.label}
                    </option>
                  ))}
                </select>
              </label>
            ))}
          </div>
          <div className={base.inline}>
            <label>
              Buscar produto
              <input id="mm-search" maxLength={100} placeholder="Nome, código ou código de barras" value={input.search} onChange={(event) => change({ search: event.target.value })} />
            </label>
            <label>
              Situação
              <select id="mm-status" value={status} onChange={(event) => setStatus(event.target.value as MinMaxStatus | "")}>
                <option value="">Todas</option>
                {FILTERS.map((value) => (
                  <option key={value} value={value}>
                    {STATUS_LABELS[value]}
                  </option>
                ))}
              </select>
            </label>
            <button type="submit" disabled={pending}>
              {pending ? "Simulando..." : "Simular"}
            </button>
          </div>
          {problem && (
            <p className={base.error} role="alert">
              {problem}
            </p>
          )}
          <ErrorNotice error={error} />
        </form>
      </section>

      {!result && !pending && (
        <section className={base.card}>
          <p>Clique em Simular para ver o mínimo e o máximo de cada produto vendido no período.</p>
        </section>
      )}

      {result && (
        <>
          <section className={base.card}>
            <h2>Resumo</h2>
            <p className={base.hint}>
              De {dayText(result.periodFrom)} a {dayText(result.periodTo)}, com {decimal(result.workingDays, 1)} dias úteis.{" "}
              {result.total} {result.total === 1 ? "produto vendido" : "produtos vendidos"} no período.
            </p>
            <div className={styles.facts}>
              <div className={styles.fact}>
                <strong>{result.below}</strong>
                <span>abaixo do mínimo</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.within}</strong>
                <span>dentro</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.above}</strong>
                <span>acima do máximo</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.noCurve}</strong>
                <span>sem curva</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.noDays}</strong>
                <span>sem dias cadastrados</span>
              </div>
            </div>
          </section>

          <section className={base.card}>
            <h2>Produtos</h2>
            <p className={base.hint}>
              {result.listed > result.products.length
                ? `Mostrando os ${result.products.length} de maior média entre ${result.listed}. Use a busca para achar os demais.`
                : `${result.listed} ${result.listed === 1 ? "produto" : "produtos"} na lista.`}{" "}
              Clique no nome para ver a conta.
            </p>
            {result.products.length === 0 ? (
              <p>Nenhum produto com esses filtros.</p>
            ) : (
              <div className={base.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Código</th>
                      <th>Produto</th>
                      <th>Curva</th>
                      <th>Média limpa</th>
                      <th>Dias</th>
                      <th>Mínimo</th>
                      <th>Máximo</th>
                      <th>Gravado</th>
                      <th>Estoque</th>
                      <th>Situação</th>
                    </tr>
                  </thead>
                  <tbody>
                    {result.products.map((row) => (
                      <tr key={row.id} className={row.id === selected ? styles.selected : undefined}>
                        <td>{row.code}</td>
                        <td>
                          <button type="button" className={styles.pick} onClick={() => setSelected(row.id)} aria-pressed={row.id === selected}>
                            {row.name}
                          </button>
                        </td>
                        <td>
                          <span className={row.curve ? styles.curve : `${styles.curve} ${styles.none}`}>{row.curve ?? "—"}</span>
                        </td>
                        <td className={styles.number}>{decimal(row.average, 4)}</td>
                        <td>
                          {daysText(row.minDays, row.maxDays)}
                          {row.daysSource === "branch" && " (filial)"}
                        </td>
                        <td className={styles.number}>{row.minimum === null ? "—" : <strong>{decimal(row.minimum, 0)}</strong>}</td>
                        <td className={styles.number}>{row.maximum === null ? "—" : <strong>{decimal(row.maximum, 0)}</strong>}</td>
                        <td className={styles.number}>{savedText(row.savedMinimum, row.savedMaximum, row.locked)}</td>
                        <td className={styles.number}>{decimal(row.stock, 3)}</td>
                        <td>
                          <span className={STATUS_CLASS[row.status]}>{STATUS_LABELS[row.status]}</span>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>

          {chosen && (
            <section className={base.card} aria-live="polite">
              <h2>A conta de {chosen.name}</h2>
              {chosen.path && <p className={base.hint}>{chosen.path}</p>}
              {chosen.daysSource && (
                <p>
                  Curva {chosen.curve}, com {daysText(chosen.minDays, chosen.maxDays)}{" "}
                  {chosen.daysSource === "branch" ? `(exceção de ${setting.branch_name})` : "(dias da rede)"}.
                </p>
              )}
              {minMaxSteps(chosen).map((step) => (
                <div key={step.label} className={base.stack}>
                  <span className={base.hint}>{step.label}</span>
                  <p className={styles.formula}>{step.formula}</p>
                </div>
              ))}
              <p>{stockText(chosen)}</p>
              <p className={base.hint}>
                Gravado no produto: {savedText(chosen.savedMinimum, chosen.savedMaximum, chosen.locked)}.{" "}
                <a href={`/produtos/${chosen.id}?aba=estoque`}>Abrir o cadastro para travar ou ver o histórico</a>
              </p>
            </section>
          )}
        </>
      )}

      </details>
    </>
  );
}

interface EditorProps {
  branchId: string;
  branchName: string;
  list: CoverageList;
  onChange: (list: CoverageList) => void;
}

/** Dias de cobertura por subcategoria: os da rede e a exceção da filial. */
function CoverageEditor({ branchId, branchName, list, onChange }: EditorProps) {
  const [scope, setScope] = useState<"group" | "branch">(list.canManageGroup ? "group" : "branch");
  // Só os campos que a pessoa alterou em cada linha; o resto vem do que está gravado.
  const [drafts, setDrafts] = useState<Record<string, Partial<CoverageDraft>>>({});
  const [standard, setStandard] = useState<CoverageDraft>(() => draftOf(list.standard ?? DEFAULT_COVERAGE));
  const [filter, setFilter] = useState("");
  const [message, setMessage] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();

  const canEdit = scope === "group" ? list.canManageGroup : list.canManageBranch;
  const wanted = filter.trim().toLocaleLowerCase("pt-BR");
  const rows = list.rules.filter((rule) => wanted === "" || rule.path.toLocaleLowerCase("pt-BR").includes(wanted));
  const shown = rows.slice(0, 200);
  const missing = list.rules.filter((rule) => rule.group === null).length;
  const savedStandard = draftOf(list.standard ?? DEFAULT_COVERAGE);
  const standardChanged = COVERAGE_FIELDS.some((field) => standard[field].trim() !== savedStandard[field]);
  const key = (categoryId: string) => `${scope}:${categoryId}`;

  const run = (work: () => ReturnType<typeof saveStockCoverage>, done: (filled?: number) => string, clear?: string) => {
    setProblem(null);
    setMessage(null);
    startTransition(async () => {
      const response = await work();
      if (response.ok) {
        onChange(response.data);
        setError(undefined);
        setMessage(done(response.filled));
        if (clear) setDrafts((previous) => Object.fromEntries(Object.entries(previous).filter(([id]) => id !== clear)));
      } else {
        setError(response.error);
      }
    });
  };
  const save = (categoryId: string, draft: CoverageDraft, path: string) => {
    const parsed = parseCoverage(draft);
    if ("problem" in parsed) {
      setMessage(null);
      setProblem(`${path}: ${parsed.problem}`);
      return;
    }
    run(() => saveStockCoverage(branchId, categoryId, scope, parsed.days), () => `Dias de ${path} gravados.`, key(categoryId));
  };
  const remove = (categoryId: string, path: string) =>
    run(
      () => saveStockCoverage(branchId, categoryId, scope, null),
      () => (scope === "branch" ? `${path} voltou a usar os dias da rede em ${branchName}.` : `${path} ficou sem dias na rede.`),
      key(categoryId),
    );
  const withStandard = (work: (days: CoverageDays) => ReturnType<typeof saveStockCoverage>, done: (filled?: number) => string) => {
    const parsed = parseCoverage(standard);
    if ("problem" in parsed) {
      setMessage(null);
      setProblem(`Padrão: ${parsed.problem}`);
      return;
    }
    run(() => work(parsed.days), done);
  };
  const saveStandard = () =>
    withStandard((days) => saveCoverageDefault(branchId, days), () => "Padrão gravado: as próximas subcategorias já nascem com estes dias. As que já existem não mudaram.");
  const fill = () => {
    withStandard(
      (days) => fillStockCoverage(branchId, days),
      (filled) => (filled === 1 ? "1 subcategoria preenchida com o padrão." : `${filled ?? 0} subcategorias preenchidas com o padrão.`),
    );
  };

  return (
    <section className={base.card}>
      <h2>Dias de cobertura por subcategoria</h2>
      <p className={base.hint}>
        Para cada curva, quantos dias de venda o estoque mínimo e o máximo devem cobrir. Os dias da rede valem para todas as
        filiais; a exceção vale só para {branchName} e vence os da rede. Subcategoria sem dias não tem mínimo e máximo. Estes
        dias ficam gravados.
      </p>
      <div className={base.inline}>
        <label>
          Editar
          <select id="cov-scope" value={scope} onChange={(event) => setScope(event.target.value as "group" | "branch")}>
            <option value="group">Dias da rede</option>
            <option value="branch">Exceção de {branchName}</option>
          </select>
        </label>
        <label>
          Filtrar subcategoria
          <input id="cov-filter" maxLength={80} placeholder="Departamento, categoria ou subcategoria" value={filter} onChange={(event) => setFilter(event.target.value)} />
        </label>
      </div>
      {!canEdit && (
        <p className={base.hint}>
          {scope === "group"
            ? "Os dias da rede são alterados por quem configura a curva ABC em todas as filiais."
            : "Você não tem permissão para alterar os dias desta filial."}
        </p>
      )}
      {scope === "group" && list.canManageGroup && (
        <div className={base.stack}>
          <p className={base.hint}>
            Toda subcategoria nova já é criada com o padrão abaixo.{" "}
            {missing === 0
              ? "Todas as subcategorias já têm dias na rede."
              : `${missing} ${missing === 1 ? "subcategoria ainda não tem" : "subcategorias ainda não têm"} dias na rede. Preencha todas de uma vez com o padrão abaixo.`}
          </p>
          <div className={base.tableWrap}>
            <table className={styles.days}>
              <thead>
                <tr>
                  <th>Padrão</th>
                  {DAY_HEADS.map((head) => (
                    <th key={head}>{head}</th>
                  ))}
                  <th />
                </tr>
              </thead>
              <tbody>
                <tr>
                  <td>Dias das subcategorias novas</td>
                  {COVERAGE_FIELDS.map((field, index) => (
                    <td key={field}>
                      <input
                        id={`cov-std-${field}`}
                        aria-label={`Padrão: ${DAY_HEADS[index]}`}
                        inputMode="numeric"
                        maxLength={3}
                        value={standard[field]}
                        onChange={(event) => setStandard((previous) => ({ ...previous, [field]: event.target.value }))}
                      />
                    </td>
                  ))}
                  <td>
                    <button type="button" disabled={pending || !standardChanged} onClick={saveStandard}>
                      Salvar padrão
                    </button>{" "}
                    <button type="button" disabled={pending || missing === 0} onClick={fill}>
                      Preencher as vazias com o padrão
                    </button>
                  </td>
                </tr>
              </tbody>
            </table>
          </div>
        </div>
      )}
      {problem && (
        <p className={base.error} role="alert">
          {problem}
        </p>
      )}
      {message && (
        <p className={base.success} role="status">
          {message}
        </p>
      )}
      <ErrorNotice error={error} />
      {list.rules.length === 0 ? (
        <p>Não há subcategorias cadastradas. Cadastre departamentos, categorias e subcategorias em Produtos.</p>
      ) : (
        <>
          <div className={base.tableWrap}>
            <table className={styles.days}>
              <thead>
                <tr>
                  <th>Subcategoria</th>
                  {DAY_HEADS.map((head) => (
                    <th key={head}>{head}</th>
                  ))}
                  <th />
                </tr>
              </thead>
              <tbody>
                {shown.map((rule) => {
                  const saved = scope === "group" ? rule.group : rule.branch;
                  const edited = drafts[key(rule.categoryId)];
                  const draft = { ...draftOf(saved), ...edited };
                  const dirty = edited !== undefined;
                  return (
                    <tr key={rule.categoryId}>
                      <td>
                        {rule.path}
                        {scope === "branch" && (
                          <>
                            <br />
                            <small className={base.hint}>
                              {rule.group
                                ? `Rede: ${COVERAGE_FIELDS.map((field) => rule.group?.[field]).join(" · ")}`
                                : "Sem dias na rede"}
                            </small>
                          </>
                        )}
                      </td>
                      {COVERAGE_FIELDS.map((field, index) => (
                        <td key={field}>
                          <input
                            aria-label={`${rule.path}: ${DAY_HEADS[index]}`}
                            inputMode="numeric"
                            maxLength={3}
                            disabled={!canEdit}
                            value={draft[field]}
                            onChange={(event) =>
                              setDrafts((previous) => ({ ...previous, [key(rule.categoryId)]: { ...edited, [field]: event.target.value } }))
                            }
                          />
                        </td>
                      ))}
                      <td>
                        <div className={base.inline}>
                          <button type="button" disabled={!canEdit || pending || !dirty} onClick={() => save(rule.categoryId, draft, rule.path)}>
                            Salvar
                          </button>
                          {saved && (
                            <button type="button" disabled={!canEdit || pending} onClick={() => remove(rule.categoryId, rule.path)}>
                              {scope === "branch" ? "Usar os da rede" : "Tirar os dias"}
                            </button>
                          )}
                        </div>
                      </td>
                    </tr>
                  );
                })}
              </tbody>
            </table>
          </div>
          {rows.length > shown.length && (
            <p className={base.hint}>
              Mostrando {shown.length} de {rows.length} subcategorias. Use o filtro para achar as demais.
            </p>
          )}
          {rows.length === 0 && <p>Nenhuma subcategoria com esse filtro.</p>}
        </>
      )}
    </section>
  );
}

interface SaveProps {
  setting: ProductAbcSettingRow;
  saved: MinMaxSettings;
  onSaved: () => void;
}

/** Aviso com os motivos de haver produto sem mínimo e máximo. Some quando não falta nada. */
function GapsNotice({ branchId, branchName, gaps }: { branchId: string; branchName: string; gaps: MinMaxSettings["gaps"] }) {
  const lines = gapLines(gaps);
  if (lines.length === 0) return null;
  return (
    <section className={base.card} aria-label="Produtos sem mínimo e máximo">
      <h2>Produtos que ficam sem mínimo e máximo em {branchName}</h2>
      <ul className={base.bullets}>
        {lines.map((line) => (
          <li key={line.id}>
            <strong className={line.id === "curve" && gaps.curveRan ? undefined : base.warning}>{line.text}.</strong> {line.action}{" "}
            {line.id === "category" && <Link href="/manutencao-produtos">Abrir a Manutenção de produtos</Link>}
            {line.id === "curve" && <Link href={`/produtos/configuracoes-estoque?filial=${branchId}`}>Ver a curva ABC</Link>}
          </li>
        ))}
      </ul>
      <p className={base.hint}>
        {gaps.ready === 0
          ? "Nenhum produto tem tudo para a conta ainda: resolva os pontos acima antes de gravar."
          : `${decimal(gaps.ready, 0)} ${gaps.ready === 1 ? "produto tem" : "produtos têm"} tudo para a conta. Depois de acertar os outros, confira o que muda e grave.`}
      </p>
    </section>
  );
}

/** Grava o mínimo e o máximo nos produtos da filial, com os parâmetros oficiais dela. */
function SaveSection({ setting, saved, onSaved }: SaveProps) {
  const [current, setCurrent] = useState(saved);
  const [autoEnabled, setAutoEnabled] = useState(saved.autoEnabled);
  const [preview, setPreview] = useState<MinMaxChange | null>(null);
  const [message, setMessage] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();

  const dirty = autoEnabled !== current.autoEnabled;
  const begin = () => {
    setMessage(null);
    setError(undefined);
  };
  const saveAuto = () => {
    begin();
    startTransition(async () => {
      const response = await saveMinMaxSettings(setting.branch_id, {
        sensitivity: String(current.sensitivity), floor: String(current.floor), minSales: String(current.minSales), autoEnabled,
      });
      if (response.ok) {
        setCurrent(response.data);
        setMessage(response.data.autoEnabled ? "Rotina ligada." : "Rotina desligada.");
      } else setError(response.error);
    });
  };
  const check = () => {
    begin();
    startTransition(async () => {
      const response = await previewStockMinMax(setting.branch_id);
      if (response.ok) setPreview(response.data);
      else setError(response.error);
    });
  };
  const save = () => {
    begin();
    startTransition(async () => {
      const response = await saveStockMinMax(setting.branch_id);
      if (response.ok) {
        setPreview(null);
        setMessage(`Gravado. ${changeSummary(response.data, true)}`);
        if (response.settings) {
          setCurrent(response.settings);
          setAutoEnabled(response.settings.autoEnabled);
        }
        onSaved();
      } else setError(response.error);
    });
  };

  return (
    <section className={base.card}>
      <h2>Gravar mínimo e máximo</h2>
      <p className={base.hint}>
        Grava o mínimo e o máximo em cada produto de {setting.branch_name}, com os parâmetros oficiais da filial: o período de{" "}
        {setting.period_days} dias da curva ABC, o expediente, os dias de cobertura desta aba e o corte das vendas atípicas da aba
        Demanda. Produto travado à mão fica como está.
      </p>
      <p>
        {current.lastRunAt
          ? `Última gravação em ${moment(current.lastRunAt)}: ${current.saved} ${current.saved === 1 ? "produto" : "produtos"} com mínimo e máximo, ${current.locked} ${current.locked === 1 ? "travado" : "travados"}.`
          : "Ainda não houve gravação nesta filial."}{" "}
        {current.autoEnabled
          ? "Rotina ligada: o Suri refaz o mínimo e o máximo a cada recálculo da curva ABC."
          : current.lastRunAt
            ? "Rotina desligada: só muda quando você gravar aqui."
            : "A primeira gravação liga a rotina, que refaz a conta a cada recálculo da curva ABC."}
      </p>
      {!current.canManage ? (
        <p className={base.hint}>Você não tem permissão para gravar nesta filial.</p>
      ) : (
        <>
          <div className={base.inline}>
            <label className={base.check}>
              <input id="save-auto" type="checkbox" checked={autoEnabled} onChange={(event) => setAutoEnabled(event.target.checked)} />
              Refazer a cada recálculo da curva
            </label>
          </div>
          <div className={base.inline}>
            <button type="button" disabled={pending || !dirty} onClick={saveAuto}>
              Salvar rotina
            </button>
            <button type="button" disabled={pending || dirty} onClick={check}>
              {pending ? "Aguarde..." : "Conferir o que muda"}
            </button>
          </div>
          {dirty && <p className={base.hint}>Salve a rotina antes de conferir o que muda.</p>}
        </>
      )}
      {preview && (
        <div className={base.stack}>
          <p className={styles.formula}>
            Vendas de {dayText((preview.periodFrom ?? "").slice(0, 10))} a {dayText((preview.periodTo ?? "").slice(0, 10))}. {changeSummary(preview, false)}
          </p>
          <div className={base.inline}>
            <button type="button" disabled={pending || preview.changed === 0} onClick={save}>
              {pending ? "Gravando..." : "Gravar mínimo e máximo"}
            </button>
            <button type="button" disabled={pending} onClick={() => setPreview(null)}>
              Cancelar
            </button>
          </div>
        </div>
      )}
      {message && (
        <p className={base.success} role="status">
          {message}
        </p>
      )}
      <ErrorNotice error={error} />
    </section>
  );
}
