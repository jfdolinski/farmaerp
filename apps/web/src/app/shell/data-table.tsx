"use client";

import { type ReactNode, useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore } from "react";
import styles from "./data-table.module.css";
import {
  defaultPrefs,
  moveColumn,
  onScrollbar,
  PAGE_SIZES,
  pageOf,
  parsePrefs,
  searchRows,
  sortRows,
  type TableColumn,
  type TablePrefs,
  toggleColumn,
  visibleColumns,
} from "./data-table-logic";

export type { TableColumn } from "./data-table-logic";

export interface DataTableColumn<Row> extends TableColumn<Row> {
  /** Célula diferente do texto (link, etiquetas). */
  render?: (row: Row) => ReactNode;
}

const STORE_EVENT = "suri-stored-value";

/**
 * Valor guardado no navegador (localStorage), lido sem descompasso com o servidor: no servidor e na
 * primeira pintura vale null; depois, o guardado. Mudou em outra aba, muda aqui também.
 */
export function useStoredValue(key: string): [string | null, (value: string | null) => void] {
  const subscribe = useCallback((notify: () => void) => {
    const onStorage = (event: Event) => {
      if (event instanceof StorageEvent ? event.key === key : (event as CustomEvent<string>).detail === key) notify();
    };
    window.addEventListener("storage", onStorage);
    window.addEventListener(STORE_EVENT, onStorage);
    return () => {
      window.removeEventListener("storage", onStorage);
      window.removeEventListener(STORE_EVENT, onStorage);
    };
  }, [key]);
  const value = useSyncExternalStore(
    subscribe,
    () => {
      try {
        return window.localStorage.getItem(key);
      } catch {
        return null;
      }
    },
    () => null,
  );
  const set = useCallback(
    (next: string | null) => {
      try {
        if (next === null) window.localStorage.removeItem(key);
        else window.localStorage.setItem(key, next);
      } catch {
        // Navegador sem armazenamento (modo privado): vale só enquanto a tela está aberta.
      }
      window.dispatchEvent(new CustomEvent(STORE_EVENT, { detail: key }));
    },
    [key],
  );
  return [value, set];
}

function PencilIcon() {
  return (
    <svg viewBox="0 0 20 20" width="16" height="16" aria-hidden="true">
      <path
        d="M13.6 2.9a2 2 0 0 1 2.8 0l.7.7a2 2 0 0 1 0 2.8L7 16.5 3 17l.5-4 10.1-10.1Zm-1.4 3.2-7 7-.3 1.9 1.9-.3 7-7-1.6-1.6Z"
        fill="currentColor"
      />
    </svg>
  );
}

/**
 * Tabela das listas da retaguarda: uma pesquisa para todas as colunas, ordem pelo título, páginas
 * (10 por padrão) e o editor de colunas (lápis) para ordenar e ocultar. O que a pessoa escolhe fica
 * guardado no navegador, por pessoa ([storageKey] já deve trazer quem é).
 */
export function DataTable<Row>({
  rows,
  columns,
  storageKey,
  rowKey,
  defaultSort,
  resetKey = "",
  onRowClick,
  summary,
  actions,
  emptyText = "Nada aqui.",
  itemLabel = ["item", "itens"],
}: {
  rows: Row[];
  columns: DataTableColumn<Row>[];
  storageKey: string;
  rowKey: (row: Row) => string;
  defaultSort: { id: string; desc: boolean };
  /** Mudou (outro filtro de fora): volta para a primeira página. */
  resetKey?: string;
  onRowClick?: (row: Row) => void;
  /** Texto ao lado da contagem (o filtro de fora que está valendo). */
  summary?: ReactNode;
  actions?: ReactNode;
  emptyText?: string;
  itemLabel?: [string, string];
}) {
  const [stored, store] = useStoredValue(storageKey);
  const prefs = useMemo(() => parsePrefs(stored, columns), [stored, columns]);
  const savePrefs = (next: TablePrefs) => store(JSON.stringify(next));
  const [query, setQuery] = useState("");
  const [sort, setSort] = useState(defaultSort);
  const [paging, setPaging] = useState({ key: "", page: 1 });
  const [editing, setEditing] = useState(false);
  const [dragging, setDragging] = useState<string | null>(null);
  const editorId = useId();
  const editorRef = useRef<HTMLDivElement>(null);
  const pencilRef = useRef<HTMLButtonElement>(null);

  // Clique fora do editor (e do lápis) fecha o editor.
  useEffect(() => {
    if (!editing) return;
    const close = (event: PointerEvent) => {
      const target = event.target as Node;
      if (editorRef.current?.contains(target) || pencilRef.current?.contains(target)) return;
      // Puxar a barra de rolagem (da página ou de uma área com rolagem) não é clicar fora.
      const root = document.documentElement;
      if (event.clientX >= root.clientWidth || event.clientY >= root.clientHeight) return;
      if (target instanceof HTMLElement && onScrollbar(event.offsetX, event.offsetY, target.clientWidth, target.clientHeight)) return;
      setEditing(false);
    };
    document.addEventListener("pointerdown", close);
    return () => document.removeEventListener("pointerdown", close);
  }, [editing]);

  const visible = useMemo(() => visibleColumns(columns, prefs), [columns, prefs]);
  const found = useMemo(() => {
    const column = columns.find((c) => c.id === sort.id);
    return sortRows(searchRows(rows, visible, query), column, sort.desc);
  }, [rows, visible, query, sort, columns]);

  // Pesquisa, ordem, quantidade ou filtro de fora mudou: primeira página.
  const pageKey = `${resetKey}|${query}|${sort.id}|${sort.desc}|${prefs.pageSize}`;
  const asked = paging.key === pageKey ? paging.page : 1;
  const { page, pages, start, end } = pageOf(found.length, prefs.pageSize, asked);
  const shown = found.slice(start, end);
  const goTo = (next: number) => setPaging({ key: pageKey, page: next });

  const toggleSort = (id: string) => setSort((current) => (current.id === id ? { id, desc: !current.desc } : { id, desc: false }));
  const labelOf = (id: string) => columns.find((c) => c.id === id)?.label ?? id;
  const count = (n: number) => `${n.toLocaleString("pt-BR")} ${n === 1 ? itemLabel[0] : itemLabel[1]}`;

  return (
    <div className={styles.wrap}>
      <div className={styles.toolbar}>
        <input
          type="search"
          className={styles.search}
          placeholder="Pesquisar em todas as colunas"
          aria-label="Pesquisar em todas as colunas"
          value={query}
          onChange={(event) => setQuery(event.target.value)}
        />
        <p className={styles.count} aria-live="polite">
          {count(found.length)}
          {summary}
          {found.length > 0 && pages > 1 && ` · mostrando ${start + 1}–${end}`}
        </p>
        <div className={styles.tools}>
          {actions}
          <label className={styles.pageSize}>
            Mostrar
            <select value={prefs.pageSize} onChange={(event) => savePrefs({ ...prefs, pageSize: Number(event.target.value) })}>
              {PAGE_SIZES.map((size) => (
                <option key={size} value={size}>
                  {size === 0 ? "Todas" : size}
                </option>
              ))}
            </select>
          </label>
          <button
            type="button"
            ref={pencilRef}
            className={styles.pencil}
            aria-label="Editar colunas"
            title="Editar colunas: ordenar e ocultar"
            aria-expanded={editing}
            aria-controls={editorId}
            onClick={() => setEditing(!editing)}
          >
            <PencilIcon />
          </button>
        </div>
      </div>

      {editing && (
        <div
          id={editorId}
          ref={editorRef}
          className={styles.editor}
          role="dialog"
          aria-label="Editar colunas"
          onKeyDown={(event) => {
            if (event.key === "Escape") setEditing(false);
          }}
        >
          <div className={styles.editorHead}>
            <strong>Colunas</strong>
            <span>Marque as que aparecem; arraste ou use as setas para mudar a ordem.</span>
          </div>
          <ol className={styles.columnList}>
            {prefs.order.map((id, index) => {
              const shownColumn = !prefs.hidden.includes(id);
              return (
                <li
                  key={id}
                  className={styles.columnItem}
                  data-dragging={dragging === id ? "" : undefined}
                  draggable
                  onDragStart={(event) => {
                    event.dataTransfer.effectAllowed = "move";
                    setDragging(id);
                  }}
                  onDragOver={(event) => {
                    if (!dragging || dragging === id) return;
                    event.preventDefault();
                    const next = moveColumn(prefs, dragging, index);
                    if (next !== prefs) savePrefs(next);
                  }}
                  onDragEnd={() => setDragging(null)}
                >
                  <span className={styles.grip} aria-hidden="true">
                    ⠿
                  </span>
                  <label className={styles.columnName}>
                    <input type="checkbox" checked={shownColumn} onChange={() => savePrefs(toggleColumn(prefs, id))} />
                    {labelOf(id)}
                  </label>
                  <button
                    type="button"
                    aria-label={`Subir ${labelOf(id)}`}
                    disabled={index === 0}
                    onClick={() => savePrefs(moveColumn(prefs, id, index - 1))}
                  >
                    ↑
                  </button>
                  <button
                    type="button"
                    aria-label={`Descer ${labelOf(id)}`}
                    disabled={index === prefs.order.length - 1}
                    onClick={() => savePrefs(moveColumn(prefs, id, index + 1))}
                  >
                    ↓
                  </button>
                </li>
              );
            })}
          </ol>
          <div className={styles.editorFoot}>
            <button type="button" onClick={() => savePrefs({ ...defaultPrefs(columns), pageSize: prefs.pageSize })}>
              Voltar ao padrão
            </button>
            <button type="button" onClick={() => setEditing(false)}>
              Fechar
            </button>
          </div>
        </div>
      )}

      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              {visible.map((column) => (
                <th key={column.id} data-num={column.numeric ? "" : undefined} aria-sort={sort.id === column.id ? (sort.desc ? "descending" : "ascending") : undefined}>
                  <button type="button" className={styles.sort} aria-pressed={sort.id === column.id} onClick={() => toggleSort(column.id)}>
                    {column.label}
                    {sort.id === column.id ? (sort.desc ? " ▼" : " ▲") : ""}
                  </button>
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {shown.length === 0 && (
              <tr>
                <td colSpan={visible.length}>{query.trim() ? "Nada encontrado com essa pesquisa." : emptyText}</td>
              </tr>
            )}
            {shown.map((row) => (
              <tr key={rowKey(row)} className={onRowClick ? styles.row : undefined} onClick={onRowClick ? () => onRowClick(row) : undefined}>
                {visible.map((column) => (
                  <td key={column.id} data-num={column.numeric ? "" : undefined}>
                    {column.render ? column.render(row) : column.text(row)}
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
      </div>

      {pages > 1 && (
        <nav className={styles.pager} aria-label="Páginas">
          <button type="button" disabled={page === 1} onClick={() => goTo(page - 1)}>
            Anterior
          </button>
          <span>
            Página {page} de {pages}
          </span>
          <button type="button" disabled={page === pages} onClick={() => goTo(page + 1)}>
            Próxima
          </button>
        </nav>
      )}
    </div>
  );
}
