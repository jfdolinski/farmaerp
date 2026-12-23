"use client";

import { useId, useMemo, useState } from "react";
import { BASES, type Basis, type Option, searchOptions, selectShown } from "./logic";
import styles from "./suggestion.module.css";

const count = new Intl.NumberFormat("pt-BR");

/**
 * Caixa de filtro sempre aberta: nome, quantos estão marcados, pesquisa, "Selecionar todos" e
 * "Limpar" no cabeçalho. Com pesquisa, "Selecionar" marca só os que aparecem e mantém os outros.
 */
export function PickBox({ title, options, picked, onChange, empty = "Nada cadastrado nos produtos." }: {
  title: string;
  options: Option[];
  picked: string[];
  onChange: (picked: string[]) => void;
  empty?: string;
}) {
  const [query, setQuery] = useState("");
  const heading = useId();
  const marked = useMemo(() => new Set(picked), [picked]);
  const shown = useMemo(() => searchOptions(options, query), [options, query]);
  const searching = query.trim() !== "";
  return (
    <section className={styles.box} role="group" aria-labelledby={heading}>
      <div className={styles.head}>
        <div className={styles.title}>
          <h3 id={heading}>{title}</h3>
          <span className={styles.count} data-picked={picked.length > 0 || undefined} aria-live="polite" aria-atomic="true">
            {count.format(picked.length)} de {count.format(options.length)}
            <span className={styles.srOnly}> selecionados</span>
          </span>
        </div>
        <input
          type="search"
          placeholder="Pesquisar"
          aria-label={`Pesquisar em ${title}`}
          value={query}
          onChange={(event) => setQuery(event.target.value)}
        />
        <div className={styles.buttons}>
          <button type="button" disabled={shown.every((option) => marked.has(option.id))} onClick={() => onChange(selectShown(picked, shown))}>
            {searching ? `Selecionar os ${count.format(shown.length)}` : "Selecionar todos"}
          </button>
          <button type="button" disabled={picked.length === 0} aria-label={`Limpar ${title}`} onClick={() => onChange([])}>
            Limpar
          </button>
        </div>
      </div>
      <ul className={styles.list}>
        {shown.length === 0 && <li className={styles.empty}>{options.length === 0 ? empty : "Nada encontrado."}</li>}
        {shown.map((option) => (
          <li key={option.id}>
            <label>
              <input
                type="checkbox"
                checked={marked.has(option.id)}
                onChange={(event) => onChange(event.target.checked ? [...picked, option.id] : picked.filter((id) => id !== option.id))}
              />
              <span>
                {option.name}
                {option.path && <small>{option.path}</small>}
              </span>
              {option.products !== undefined && <small title="Produtos com este cadastro">{count.format(option.products)}</small>}
            </label>
          </li>
        ))}
      </ul>
    </section>
  );
}

/** A base da compra: uma só. */
export function BasisPick({ value, onChange }: { value: Basis; onChange: (basis: Basis) => void }) {
  return (
    <fieldset className={styles.bases} aria-label="Base da compra">
      {BASES.map((basis) => (
        <label key={basis.id}>
          <input type="radio" name="basis" checked={value === basis.id} onChange={() => onChange(basis.id)} />
          <span>
            {basis.label}
            <small>{basis.hint}</small>
          </span>
        </label>
      ))}
    </fieldset>
  );
}
