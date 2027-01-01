"use client";

import { type FormEvent, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import type { NamedOption } from "../regras/ui";
import { formatDecimalText, MONEY } from "../shell/decimal-field";
import { MultiPick } from "../shell/multi-pick";
import styles from "../terminais/page.module.css";
import { budgetProblem, competitorProblem } from "./dva";
import { createDvaCompetitor, removeDvaCompetitor, setDvaBudget } from "./dva-actions";
import { readDecimal } from "./format";

const picked = (form: HTMLFormElement) => String(new FormData(form).get("branches") ?? "").split(",").filter(Boolean);

/** Com uma loja só, ela já vem marcada. */
const only = (branches: NamedOption[]) => (branches.length === 1 ? [branches[0].id] : []);

export function DvaBudgetForm({ branches }: { branches: NamedOption[] }) {
  const [amount, setAmount] = useState("");
  const [max, setMax] = useState("");
  // Depois de salvar, a lista de lojas recomeça.
  const [round, setRound] = useState(0);
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [saved, setSaved] = useState(false);
  const [pending, start] = useTransition();
  const edit = (change: () => void) => {
    change();
    setProblem(null);
    setSaved(false);
  };

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const branchIds = picked(event.currentTarget);
    const value = readDecimal(amount);
    const limit = readDecimal(max);
    const wrong = budgetProblem(branchIds, value, max, limit);
    setProblem(wrong);
    setSaved(false);
    if (wrong || value === null) return;
    start(async () => {
      const result = await setDvaBudget({ branchIds, amount: value, maxPerSale: limit });
      setError(result.error);
      if (result.error) return;
      setAmount("");
      setMax("");
      setRound(round + 1);
      setSaved(true);
    });
  }

  return (
    <form onSubmit={submit} className={styles.stack}>
      <div className={styles.inline}>
        <MultiPick key={round} name="branches" label="Lojas" options={branches} initial={only(branches)} allLabel="Escolha as lojas" />
        <label>
          Verba por mês (R$)
          <input inputMode="decimal" size={12} value={amount} onBlur={() => setAmount(formatDecimalText(amount, MONEY))} onChange={(event) => edit(() => setAmount(event.target.value))} />
        </label>
        <label>
          Máximo por venda (R$), opcional
          <input inputMode="decimal" size={12} value={max} onBlur={() => setMax(formatDecimalText(max, MONEY))} onChange={(event) => edit(() => setMax(event.target.value))} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar a verba"}
        </button>
      </div>
      <p className={styles.hint}>
        Vale deste mês em diante, para cada loja marcada, até você trocar. Renova no dia 1º e a sobra não acumula. Zero desliga o DVA na loja.
      </p>
      {problem && <p role="alert">{problem}</p>}
      {saved && <p role="status">✓ Verba salva.</p>}
      <ErrorNotice error={error} />
    </form>
  );
}

export function DvaCompetitorForm({ branches }: { branches: NamedOption[] }) {
  const [name, setName] = useState("");
  const [problem, setProblem] = useState<string | null>(null);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, start] = useTransition();

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const branchIds = picked(event.currentTarget);
    const wrong = competitorProblem(branchIds, name);
    setProblem(wrong);
    if (wrong) return;
    start(async () => {
      const result = await createDvaCompetitor({ branchIds, name: name.trim() });
      setError(result.error);
      // As lojas continuam marcadas: dá para cadastrar os concorrentes em seguida.
      if (!result.error) setName("");
    });
  }

  return (
    <form onSubmit={submit} className={styles.stack}>
      <div className={styles.inline}>
        <MultiPick name="branches" label="Lojas" options={branches} initial={only(branches)} allLabel="Escolha as lojas" />
        <label>
          Nome do concorrente
          <input maxLength={60} size={30} value={name} onChange={(event) => { setName(event.target.value); setProblem(null); }} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Adicionar"}
        </button>
      </div>
      {problem && <p role="alert">{problem}</p>}
      <ErrorNotice error={error} />
    </form>
  );
}

export function RemoveCompetitor({ id, name, branch }: { id: string; name: string; branch: string }) {
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, start] = useTransition();
  return (
    <div className={styles.actions}>
      <button
        type="button"
        className={styles.danger}
        disabled={pending}
        onClick={() => {
          if (!window.confirm(`Tirar ${name} da lista do caixa em ${branch}? Os lançamentos já feitos continuam.`)) return;
          start(async () => setError((await removeDvaCompetitor(id)).error));
        }}
      >
        Remover
      </button>
      <ErrorNotice error={error} />
    </div>
  );
}
