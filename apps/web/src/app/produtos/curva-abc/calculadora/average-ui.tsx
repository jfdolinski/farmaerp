"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../../error-notice";
import { DAY_MODES, dayText, decimal, WEEK_FIELDS } from "../format";
import type { ProductAbcSettingRow } from "../ui";
import { productAverageDetail, simulateProductAverage } from "./actions";
import {
  type AverageDetail,
  type AverageInput,
  averageInputProblem,
  type AverageSimulation,
  averageSteps,
  changeText,
  cutText,
} from "./average-logic";
import { workingDaysText } from "./logic";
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

const moment = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

export function AverageCalculator({ setting, yesterday }: { setting: ProductAbcSettingRow; yesterday: string }) {
  const [input, setInput] = useState<AverageInput>(() => startingInput(setting, yesterday));
  // Os parâmetros da última simulação: o detalhe do produto usa os mesmos, mesmo que a pessoa já tenha mexido nos campos.
  const [used, setUsed] = useState<AverageInput | null>(null);
  const [result, setResult] = useState<AverageSimulation | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [problem, setProblem] = useState<string | null>(null);
  const [selected, setSelected] = useState<string | null>(null);
  const [detail, setDetail] = useState<AverageDetail | null>(null);
  const [detailError, setDetailError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const [loadingDetail, startDetail] = useTransition();

  const change = (patch: Partial<AverageInput>) => setInput((previous) => ({ ...previous, ...patch }));
  const open = (productId: string | null, parameters: AverageInput) => {
    setSelected(productId);
    setDetail(null);
    setDetailError(undefined);
    if (!productId) return;
    startDetail(async () => {
      const response = await productAverageDetail(setting.branch_id, productId, parameters);
      if (response.ok) setDetail(response.data);
      else setDetailError(response.error);
    });
  };
  const simulate = (next: AverageInput) => {
    const found = averageInputProblem(next, yesterday);
    setProblem(found);
    if (found) return;
    startTransition(async () => {
      const response = await simulateProductAverage(setting.branch_id, next);
      if (response.ok) {
        setResult(response.data);
        setUsed(next);
        setError(undefined);
        const keep = response.data.products.some((row) => row.id === selected) ? selected : (response.data.products[0]?.id ?? null);
        open(keep, next);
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
          A conta usa as vendas reais de {setting.branch_name} e os mesmos dias úteis da curva ABC. Uma venda é atípica quando
          passa do limite do produto: o padrão dele (a quantidade que 75% das vendas não passam) vezes a sensibilidade, e
          nunca menos que o piso. Nada é gravado.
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
              <input id="avg-period" inputMode="numeric" value={input.periodDays} onChange={(event) => change({ periodDays: event.target.value })} />
            </label>
            <label>
              Termina em
              <input id="avg-end" type="date" max={yesterday} value={input.endOn} onChange={(event) => change({ endOn: event.target.value })} />
            </label>
            <label>
              Sensibilidade (vezes o padrão)
              <input id="avg-sensitivity" inputMode="decimal" value={input.sensitivity} onChange={(event) => change({ sensitivity: event.target.value })} onBlur={() => change({ sensitivity: formatDecimalText(input.sensitivity, PLAIN) })} />
            </label>
            <label>
              Piso do limite (unidades)
              <input id="avg-floor" inputMode="numeric" value={input.floor} onChange={(event) => change({ floor: event.target.value })} />
            </label>
            <label>
              Vendas mínimas no período
              <input id="avg-min-sales" inputMode="numeric" value={input.minSales} onChange={(event) => change({ minSales: event.target.value })} />
            </label>
          </div>
          <div className={styles.fields}>
            {WEEK_FIELDS.map(({ field, label }) => (
              <label key={field}>
                {label}
                <select
                  id={`avg-${field}`}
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
              <input id="avg-search" maxLength={100} placeholder="Nome, código ou código de barras" value={input.search} onChange={(event) => change({ search: event.target.value })} />
            </label>
            <label className={base.check}>
              <input id="avg-affected" type="checkbox" checked={input.onlyAffected} onChange={(event) => change({ onlyAffected: event.target.checked })} />
              Só os que mudam de média
            </label>
            <button type="submit" disabled={pending}>
              {pending ? "Simulando..." : "Simular"}
            </button>
            <button type="button" disabled={pending} onClick={restore}>
              Voltar aos parâmetros iniciais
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
          <p>Clique em Simular para ver a média de cada produto com e sem as vendas atípicas e os dias sem estoque.</p>
        </section>
      )}

      {result && (
        <>
          <section className={base.card}>
            <h2>Resumo</h2>
            <p className={base.hint}>
              De {dayText(result.periodFrom)} a {dayText(result.periodTo)}. Limite de cada produto: padrão × {decimal(result.cut.sensitivity, 1)},
              com piso de {result.cut.floor} un; corte só com {result.cut.minSales} vendas ou mais no período.
            </p>
            <div className={styles.facts}>
              <div className={styles.fact}>
                <strong>{decimal(result.workingDays, 1)}</strong>
                <span>dias úteis</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.total}</strong>
                <span>produtos vendidos no período</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.withAtypical}</strong>
                <span>com venda atípica</span>
              </div>
              <div className={styles.fact}>
                <strong>{result.withZeroDays}</strong>
                <span>com dias sem estoque</span>
              </div>
            </div>
            <p className={styles.formula}>{workingDaysText(result)}</p>
          </section>

          <section className={base.card}>
            <h2>Produtos</h2>
            <p className={base.hint}>
              {result.listed > result.products.length
                ? `Mostrando os ${result.products.length} de maior média entre ${result.listed}. Use a busca para achar os demais.`
                : `${result.listed} ${result.listed === 1 ? "produto" : "produtos"} na lista.`}{" "}
              Clique no nome para ver a conta e o que saiu dela.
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
                      <th>Vendido</th>
                      <th>Vendas atípicas</th>
                      <th>Dias sem estoque</th>
                      <th>Média de hoje</th>
                      <th>Sem atípicas</th>
                      <th>Sem atípicas e sem zerados</th>
                      <th>Variação</th>
                    </tr>
                  </thead>
                  <tbody>
                    {result.products.map((row) => (
                      <tr key={row.id} className={row.id === selected ? styles.selected : undefined}>
                        <td>{row.code}</td>
                        <td>
                          <button type="button" className={styles.pick} onClick={() => used && open(row.id, used)} aria-pressed={row.id === selected}>
                            {row.name}
                          </button>
                        </td>
                        <td className={styles.number}>{decimal(row.quantity, 3)}</td>
                        <td className={styles.number}>
                          {row.atypicalSales === 0 ? "—" : `${row.atypicalSales} (${decimal(row.atypicalQuantity, 3)} un)`}
                        </td>
                        <td className={styles.number}>{row.zeroDays === 0 ? "—" : decimal(row.zeroDays, 1)}</td>
                        <td className={styles.number}>{decimal(row.averageToday, 4)}</td>
                        <td className={styles.number}>{decimal(row.averageClean, 4)}</td>
                        <td className={styles.number}>
                          <strong>{decimal(row.averageAvailable, 4)}</strong>
                        </td>
                        <td className={styles.number}>{changeText(row.averageToday, row.averageAvailable)}</td>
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
              <p>{cutText(chosen, result.cut.minSales)}</p>
              {averageSteps(chosen, result.workingDays).map((step) => (
                <div key={step.label} className={base.stack}>
                  <span className={base.hint}>{step.label}</span>
                  <p className={styles.formula}>{step.formula}</p>
                </div>
              ))}
              <ErrorNotice error={detailError} />
              {loadingDetail && <p className={base.hint}>Carregando o que saiu da conta...</p>}
              {detail && detail.sales.length > 0 && (
                <>
                  <h3>Vendas tiradas da conta</h3>
                  <div className={base.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>Data</th>
                          <th>Origem</th>
                          <th>Número</th>
                          <th>Quantidade</th>
                          <th>Devolvido no período</th>
                        </tr>
                      </thead>
                      <tbody>
                        {detail.sales.map((sale) => (
                          <tr key={`${sale.origin}-${sale.number}-${sale.soldAt}`}>
                            <td>{moment(sale.soldAt)}</td>
                            <td>{sale.origin === "pdv" ? "Caixa" : "Importada"}</td>
                            <td>{sale.number}</td>
                            <td className={styles.number}>{decimal(sale.quantity, 3)}</td>
                            <td className={styles.number}>{sale.returned === 0 ? "—" : decimal(sale.returned, 3)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                </>
              )}
              {detail && detail.zeroRanges.length > 0 && (
                <>
                  <h3>Períodos sem estoque</h3>
                  <div className={base.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>De</th>
                          <th>Até</th>
                          <th>Dias úteis</th>
                        </tr>
                      </thead>
                      <tbody>
                        {detail.zeroRanges.map((range) => (
                          <tr key={range.from}>
                            <td>{dayText(range.from)}</td>
                            <td>{dayText(range.to)}</td>
                            <td className={styles.number}>{decimal(range.workingDays, 1)}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                  <p className={base.hint}>
                    Conta como dia sem estoque o dia útil com saldo zerado ou negativo e nenhuma movimentação, a partir da primeira
                    entrada do produto na filial.
                  </p>
                </>
              )}
              {detail && detail.sales.length === 0 && detail.zeroRanges.length === 0 && (
                <p className={base.hint}>Nada saiu da conta deste produto.</p>
              )}
            </section>
          )}
        </>
      )}
    </>
  );
}
