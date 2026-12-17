"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../../error-notice";
import { CURVES, DAY_MODES, dayText, decimal, WEEK_FIELDS } from "../format";
import type { ProductAbcSettingRow } from "../ui";
import { simulateProductAbc } from "./actions";
import {
  averageText,
  type CalculatorInput,
  type CurveName,
  gapText,
  inputProblem,
  movement,
  type Simulation,
  verdictText,
  workingDaysText,
} from "./logic";
import base from "../../../terminais/page.module.css";
import styles from "./calculator.module.css";
import { formatDecimalText, MONEY } from "../../../shell/decimal-field";

const curveLabel = (curve: CurveName | null) => curve ?? "sem";

function CurveTag({ curve, tone }: { curve: CurveName | null; tone?: "up" | "down" | "same" }) {
  const classes = [styles.curve, curve === null ? styles.none : "", tone === "up" ? styles.up : "", tone === "down" ? styles.down : ""];
  return <span className={classes.filter(Boolean).join(" ")}>{curveLabel(curve)}</span>;
}

/** Parâmetros gravados da filial, como ponto de partida da simulação. */
function startingInput(setting: ProductAbcSettingRow, yesterday: string): CalculatorInput {
  return {
    periodDays: String(setting.period_days),
    endOn: yesterday,
    aMin: decimal(setting.a_min),
    bMin: decimal(setting.b_min),
    cMin: decimal(setting.c_min),
    dMin: decimal(setting.d_min),
    calendar: { ...setting.calendar },
    search: "",
    onlyChanged: false,
  };
}

export function AbcCalculator({ setting, yesterday }: { setting: ProductAbcSettingRow; yesterday: string }) {
  const [input, setInput] = useState<CalculatorInput>(() => startingInput(setting, yesterday));
  const [result, setResult] = useState<Simulation | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [problem, setProblem] = useState<string | null>(null);
  const [selected, setSelected] = useState<string | null>(null);
  const [pending, startTransition] = useTransition();

  const change = (patch: Partial<CalculatorInput>) => setInput((previous) => ({ ...previous, ...patch }));
  const simulate = (next: CalculatorInput) => {
    const found = inputProblem(next, yesterday);
    setProblem(found);
    if (found) return;
    startTransition(async () => {
      const response = await simulateProductAbc(setting.branch_id, next);
      if (response.ok) {
        setResult(response.data);
        setError(undefined);
        setSelected((previous) => (response.data.products.some((row) => row.id === previous) ? previous : (response.data.products[0]?.id ?? null)));
      } else {
        setError(response.error);
      }
    });
  };
  const restore = () => {
    const start = startingInput(setting, yesterday);
    setInput(start);
    simulate(start);
  };
  const chosen = result?.products.find((row) => row.id === selected) ?? null;

  return (
    <>
      <section className={base.card}>
        <h2>Parâmetros da simulação</h2>
        <p className={base.hint}>
          Começa com os parâmetros gravados de {setting.branch_name}. Mude o que quiser e clique em Simular: a conta usa as
          vendas reais da filial e não grava nada.
        </p>
        <form
          className={base.stack}
          onSubmit={(event) => {
            event.preventDefault();
            simulate(input);
          }}
        >
          <div className={styles.fields}>
            <label>
              Dias do período
              <input id="calc-period" inputMode="numeric" value={input.periodDays} onChange={(event) => change({ periodDays: event.target.value })} />
            </label>
            <label>
              Termina em
              <input id="calc-end" type="date" max={yesterday} value={input.endOn} onChange={(event) => change({ endOn: event.target.value })} />
            </label>
            {(["aMin", "bMin", "cMin", "dMin"] as const).map((field, index) => (
              <label key={field}>
                {CURVES[index]} a partir de
                <input id={`calc-${field}`} inputMode="decimal" value={input[field]} onChange={(event) => change({ [field]: event.target.value })} onBlur={() => change({ [field]: formatDecimalText(input[field], MONEY) })} />
              </label>
            ))}
          </div>
          <div className={styles.fields}>
            {WEEK_FIELDS.map(({ field, label }) => (
              <label key={field}>
                {label}
                <select
                  id={`calc-${field}`}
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
              <input id="calc-search" maxLength={100} placeholder="Nome, código ou código de barras" value={input.search} onChange={(event) => change({ search: event.target.value })} />
            </label>
            <label className={base.check}>
              <input id="calc-changed" type="checkbox" checked={input.onlyChanged} onChange={(event) => change({ onlyChanged: event.target.checked })} />
              Só os que mudam de curva
            </label>
            <button type="submit" disabled={pending}>
              {pending ? "Simulando..." : "Simular"}
            </button>
            <button type="button" disabled={pending} onClick={restore}>
              Voltar aos parâmetros da filial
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
          <p>Clique em Simular para ver os dias úteis, a contagem por curva e a conta de cada produto.</p>
        </section>
      )}

      {result && (
        <>
          <section className={base.card}>
            <h2>Dias úteis do período</h2>
            <p className={base.hint}>
              De {dayText(result.periodFrom)} a {dayText(result.periodTo)}. Os feriados nacionais e os cadastrados para a filial já
              entram na conta.
            </p>
            <div className={styles.facts}>
              <div className={styles.fact}>
                <strong>{result.periodDays}</strong>
                <span>dias corridos</span>
              </div>
              <div className={styles.fact}>
                <strong>{decimal(result.workingDays, 1)}</strong>
                <span>dias úteis</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.halfDays}</strong>
                <span>dias de meio período</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.closedDays}</strong>
                <span>dias fechados</span>
              </div>
            </div>
            <p className={styles.formula}>{workingDaysText(result)}</p>
          </section>

          <section className={base.card}>
            <h2>Produtos por curva</h2>
            <p className={base.hint}>
              {result.changed === 0
                ? `Nenhum dos ${result.total} produtos mudaria de curva.`
                : `${result.changed} de ${result.total} produtos mudariam de curva.`}{" "}
              Entram os produtos vendidos no período e os que têm curva hoje.
            </p>
            <div className={base.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Curva</th>
                    <th>Média mensal mínima</th>
                    <th>Venda mínima no período</th>
                    <th>Hoje</th>
                    <th>Na simulação</th>
                    <th>Diferença</th>
                  </tr>
                </thead>
                <tbody>
                  {([...CURVES, null] as (CurveName | null)[]).map((curve) => {
                    const key = curve ?? "none";
                    const min = curve === null ? null : result.mins[`${curve.toLowerCase()}Min` as keyof Simulation["mins"]];
                    const difference = result.simulated[key] - result.current[key];
                    return (
                      <tr key={key}>
                        <td>
                          <CurveTag curve={curve} />
                        </td>
                        <td className={styles.number}>{min === null ? "abaixo da D" : decimal(min)}</td>
                        <td className={styles.number}>{min === null || result.workingDays <= 0 ? "—" : `${decimal((min * result.workingDays) / 30, 2)} un`}</td>
                        <td className={styles.number}>{result.current[key]}</td>
                        <td className={styles.number}>{result.simulated[key]}</td>
                        <td className={styles.number}>{difference > 0 ? `+${difference}` : difference}</td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          </section>

          <section className={base.card}>
            <h2>Produtos</h2>
            <p className={base.hint}>
              {result.listed > result.products.length
                ? `Mostrando os ${result.products.length} de maior média entre ${result.listed}. Use a busca para achar os demais.`
                : `${result.listed} ${result.listed === 1 ? "produto" : "produtos"} na lista.`}{" "}
              Clique no nome para ver a conta do produto.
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
                      <th>Vendido no período</th>
                      <th>Média mensal</th>
                      <th>Curva hoje</th>
                      <th>Na simulação</th>
                      <th>Falta para subir</th>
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
                          {row.categoryRule && <small> · faixas da subcategoria</small>}
                        </td>
                        <td className={styles.number}>{decimal(row.quantity, 3)}</td>
                        <td className={styles.number}>{decimal(row.average, 4)}</td>
                        <td>
                          <CurveTag curve={row.currentCurve} />
                        </td>
                        <td>
                          <CurveTag curve={row.simulatedCurve} tone={movement(row)} />
                        </td>
                        <td className={styles.number}>{gapText(row, result.workingDays)}</td>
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
              <p className={styles.formula}>média mensal = vendido no período ÷ dias úteis × 30</p>
              <p className={styles.formula}>{averageText(chosen, result.workingDays)}</p>
              <p>{verdictText(chosen)}</p>
              <p className={base.hint}>
                {chosen.categoryRule
                  ? `Este produto usa as faixas próprias da subcategoria ${chosen.category ?? ""}: A ${decimal(chosen.aMin)}, B ${decimal(chosen.bMin)}, C ${decimal(chosen.cMin)} e D ${decimal(chosen.dMin)}.`
                  : "Este produto usa as faixas da simulação."}{" "}
                Curva gravada hoje: {curveLabel(chosen.currentCurve)}.
              </p>
            </section>
          )}
        </>
      )}
    </>
  );
}
