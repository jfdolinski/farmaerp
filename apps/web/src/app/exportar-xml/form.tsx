"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { formatCnpj } from "../importacoes/labels";
import styles from "../terminais/page.module.css";
import { type ExportFormState, requestExport } from "./actions";
import { type ExportCompany, KINDS, monthRange } from "./labels";
import own from "./page.module.css";

/** Pedido de exportação: empresa ou filial, período e tipos de documento. */
export function ExportForm({ companies, today, busy }: { companies: ExportCompany[]; today: string; busy: boolean }) {
  const [state, action, pending] = useActionState<ExportFormState, FormData>(requestExport, {});
  const [companyId, setCompanyId] = useState(companies[0]?.id ?? "");
  const last = monthRange(today, -1);
  const [from, setFrom] = useState(last.from);
  const [to, setTo] = useState(last.to);
  const [kinds, setKinds] = useState<string[]>(KINDS.map((kind) => kind.id));
  const company = companies.find((item) => item.id === companyId);
  const setMonth = (shift: number) => {
    const range = monthRange(today, shift);
    setFrom(range.from);
    setTo(range.to);
  };
  const toggle = (id: string) => setKinds((current) => (current.includes(id) ? current.filter((kind) => kind !== id) : [...current, id]));
  const valid = companyId !== "" && from !== "" && to !== "" && from <= to && kinds.length > 0;

  return (
    <form action={action} className={styles.stack}>
      <div className={styles.grid}>
        <label>
          Empresa
          <select name="companyId" value={companyId} onChange={(event) => setCompanyId(event.target.value)} required>
            {companies.map((item) => (
              <option key={item.id} value={item.id}>{item.name}</option>
            ))}
          </select>
        </label>
        <label>
          Filial
          {/* A chave troca a lista quando a empresa muda e volta para "todas". */}
          <select name="branchId" key={companyId} defaultValue="">
            <option value="">Todas as filiais da empresa</option>
            {(company?.branches ?? []).map((branch) => (
              <option key={branch.id} value={branch.id}>{branch.name} ({formatCnpj(branch.cnpj)})</option>
            ))}
          </select>
        </label>
        <label>
          De
          <input type="date" name="from" value={from} max={today} onChange={(event) => setFrom(event.target.value)} required />
        </label>
        <label>
          Até
          <input type="date" name="to" value={to} min={from} onChange={(event) => setTo(event.target.value)} required />
        </label>
      </div>
      <div className={own.shortcuts}>
        <button type="button" onClick={() => setMonth(-1)}>Mês passado</button>
        <button type="button" onClick={() => setMonth(0)}>Este mês</button>
      </div>
      <fieldset className={styles.fieldset}>
        <legend>O que entra no arquivo</legend>
        <div className={own.kinds}>
          {KINDS.map((kind) => (
            <label key={kind.id} className={styles.check} title={kind.hint}>
              <input type="checkbox" name="kinds" value={kind.id} checked={kinds.includes(kind.id)} onChange={() => toggle(kind.id)} />
              <span>
                {kind.label}
                <small className={own.kindHint}>{kind.hint}</small>
              </span>
            </label>
          ))}
        </div>
      </fieldset>
      <div className={own.shortcuts}>
        <button type="submit" disabled={pending || busy || !valid}>
          {pending ? "Pedindo..." : "Exportar"}
        </button>
        {busy && <span className={styles.hint}>Aguarde a exportação em andamento terminar para pedir outra.</span>}
      </div>
      {state.queued && !busy && <p className={styles.success}>Exportação pedida. O arquivo aparece na lista abaixo quando ficar pronto.</p>}
      <ErrorNotice error={state.error} />
    </form>
  );
}
