"use client";

import { useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../../error-notice";
import { formatDecimalText, PLAIN } from "../../shell/decimal-field";
import { saveMinMaxSettings } from "../curva-abc/calculadora/actions";
import { averageInputProblem } from "../curva-abc/calculadora/average-logic";
import type { MinMaxSettings } from "../curva-abc/calculadora/minmax-logic";
import styles from "../curva-abc/calculadora/calculator.module.css";
import base from "../../terminais/page.module.css";

/** O corte das vendas atípicas da filial: vale na gravação do mínimo e máximo e na rotina. */
export function DemandCutForm({ branchId, branchName, saved }: { branchId: string; branchName: string; saved: MinMaxSettings }) {
  const [current, setCurrent] = useState(saved);
  const [cut, setCut] = useState({ sensitivity: String(saved.sensitivity).replace(".", ","), floor: String(saved.floor), minSales: String(saved.minSales) });
  const [message, setMessage] = useState<string | null>(null);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();

  const changeCut = (patch: Partial<typeof cut>) => setCut((previous) => ({ ...previous, ...patch }));
  const dirty =
    Number(cut.sensitivity.trim().replace(",", ".")) !== current.sensitivity || Number(cut.floor) !== current.floor || Number(cut.minSales) !== current.minSales;
  const save = () => {
    setMessage(null);
    setError(undefined);
    const found = averageInputProblem({ periodDays: "30", endOn: "2000-01-01", calendar: {}, search: "", onlyAffected: false, ...cut }, "2000-01-01");
    setProblem(found);
    if (found) return;
    startTransition(async () => {
      const response = await saveMinMaxSettings(branchId, { ...cut, autoEnabled: current.autoEnabled });
      if (response.ok) {
        setCurrent(response.data);
        setMessage("Corte salvo. Ele vale na próxima gravação do mínimo e máximo.");
      } else setError(response.error);
    });
  };

  return (
    <section className={base.card}>
      <h2>Corte das vendas atípicas</h2>
      <p className={base.hint}>
        A média mensal de {branchName} deixa de fora as vendas atípicas e os dias sem estoque. Uma venda é atípica quando passa do padrão do
        produto vezes a sensibilidade, e nunca menos que o piso. Este corte decide a média usada no mínimo e no máximo.
      </p>
      <div className={styles.fields}>
        <label>
          Sensibilidade (vezes o padrão)
          <input id="save-sensitivity" inputMode="decimal" value={cut.sensitivity} onChange={(event) => changeCut({ sensitivity: event.target.value })} onBlur={() => changeCut({ sensitivity: formatDecimalText(cut.sensitivity, PLAIN) })} />
        </label>
        <label>
          Piso do limite (unidades)
          <input id="save-floor" inputMode="numeric" value={cut.floor} onChange={(event) => changeCut({ floor: event.target.value })} />
        </label>
        <label>
          Vendas mínimas no período
          <input id="save-min-sales" inputMode="numeric" value={cut.minSales} onChange={(event) => changeCut({ minSales: event.target.value })} />
        </label>
      </div>
      <div className={base.inline}>
        <button type="button" disabled={pending || !dirty || !current.canManage} onClick={save}>
          {pending ? "Salvando..." : "Salvar corte"}
        </button>
      </div>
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
    </section>
  );
}
