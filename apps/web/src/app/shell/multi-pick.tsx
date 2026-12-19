"use client";

import { useEffect, useMemo, useRef, useState } from "react";
import { fold } from "./data-table-logic";
import styles from "./multi-pick.module.css";

/**
 * Filtro de vários itens num formulário comum: o botão mostra quantos estão marcados e abre a lista
 * com pesquisa. O valor vai no campo [name], com os ids separados por vírgula.
 */
export function MultiPick({
  name,
  label,
  options,
  initial,
  allLabel = "Todos",
}: {
  name: string;
  label: string;
  options: { id: string; name: string }[];
  initial: string[];
  allLabel?: string;
}) {
  const [picked, setPicked] = useState(() => new Set(initial.filter((id) => options.some((o) => o.id === id))));
  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState("");
  const boxRef = useRef<HTMLDivElement>(null);

  // Clique fora ou Esc fecha a lista.
  useEffect(() => {
    if (!open) return;
    const close = (event: PointerEvent) => {
      if (!boxRef.current?.contains(event.target as Node)) setOpen(false);
    };
    document.addEventListener("pointerdown", close);
    return () => document.removeEventListener("pointerdown", close);
  }, [open]);

  const shown = useMemo(() => {
    const words = fold(query).split(/\s+/).filter(Boolean);
    return words.length === 0 ? options : options.filter((option) => words.every((word) => fold(option.name).includes(word)));
  }, [options, query]);
  const toggle = (id: string) => {
    const next = new Set(picked);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    setPicked(next);
  };
  const summary =
    picked.size === 0 ? allLabel : picked.size === 1 ? (options.find((o) => picked.has(o.id))?.name ?? "1 marcado") : `${picked.size} marcados`;

  return (
    <div
      className={styles.box}
      ref={boxRef}
      onKeyDown={(event) => {
        if (event.key === "Escape") setOpen(false);
      }}
    >
      <span className={styles.label}>{label}</span>
      <input type="hidden" name={name} value={[...picked].join(",")} />
      <button type="button" className={styles.button} aria-expanded={open} aria-haspopup="listbox" onClick={() => setOpen(!open)}>
        <span>{summary}</span>
        <span aria-hidden="true">▾</span>
      </button>
      {open && (
        <div className={styles.panel} role="group" aria-label={label}>
          <input
            type="search"
            autoFocus
            placeholder="Pesquisar"
            aria-label={`Pesquisar em ${label.toLowerCase()}`}
            value={query}
            onChange={(event) => setQuery(event.target.value)}
            onKeyDown={(event) => {
              // Enter na pesquisa não envia o formulário dos filtros.
              if (event.key === "Enter") event.preventDefault();
            }}
          />
          <ul className={styles.list}>
            {shown.length === 0 && <li className={styles.empty}>Nada encontrado.</li>}
            {shown.map((option) => (
              <li key={option.id}>
                <label>
                  <input type="checkbox" checked={picked.has(option.id)} onChange={() => toggle(option.id)} />
                  {option.name}
                </label>
              </li>
            ))}
          </ul>
          <div className={styles.foot}>
            <button type="button" onClick={() => setPicked(new Set())} disabled={picked.size === 0}>
              Limpar
            </button>
            <button type="button" onClick={() => setOpen(false)}>
              Fechar
            </button>
          </div>
        </div>
      )}
    </div>
  );
}
