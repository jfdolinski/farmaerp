"use client";

import { type ReactNode, useCallback, useEffect, useId, useMemo, useRef, useState, useSyncExternalStore } from "react";
import styles from "./data-table.module.css";
import {
  alignColumn,
  alignOf,
  COLUMN_ALIGNS,
  type ColumnAlign,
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

/** Seleção de linhas: a caixa em cada linha e a de marcar todas (as da pesquisa, em todas as páginas). */
export interface DataTableSelection<Row> {
  selected: ReadonlySet<string>;
  onChange: (next: Set<string>) => void;
  /** Linhas que não podem ser marcadas ficam sem a caixa. */
  canSelect?: (row: Row) => boolean;
  /** Nome da linha para o leitor de tela ("título 12 de ALFAMA"). */
  label: (row: Row) => string;
}

/** Id da ordem "marcadas primeiro" (o título da coluna de seleção). */
const SELECTED_SORT = "__selected";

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

const ALIGN_LABELS: Record<ColumnAlign, string> = { left: "à esquerda", center: "centralizado", right: "à direita" };
/** Início de cada linha do desenho: três linhas de tamanhos diferentes, encostadas no lado escolhido. */
const ALIGN_LINES: Record<ColumnAlign, [number, number][]> = {
  left: [[3, 14], [3, 8], [3, 11]],
  center: [[3, 14], [6, 8], [4.5, 11]],
  right: [[3, 14], [9, 8], [6, 11]],
};

function AlignIcon({ align }: { align: ColumnAlign }) {
  return (
    <svg viewBox="0 0 20 20" width="14" height="14" aria-hidden="true">
      {ALIGN_LINES[align].map(([x, width], index) => (
        <rect key={index} x={x} y={4 + index * 5} width={width} height="2" rx="1" fill="currentColor" />
      ))}
    </svg>
  );
}

/**
 * Tabela das listas da retaguarda: uma pesquisa para todas as colunas, ordem pelo título, páginas
 * (10 por padrão) e o editor de colunas (lápis) para ordenar, ocultar e alinhar. O que a pessoa escolhe fica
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
  selection,
  rowTone,
  activeRow,
  onRowFocus,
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
  selection?: DataTableSelection<Row>;
  /** Cor da linha inteira ("warning" para o que pede atenção; "up" e "down" para preço que sobe e que baixa; "negative" escreve a linha em vermelho). */
  rowTone?: (row: Row) => "warning" | "up" | "down" | "negative" | undefined;
  /** Linha em foco (a chave dela): fica marcada na lateral. */
  activeRow?: string;
  /** Clicou na linha ou entrou num campo dela. */
  onRowFocus?: (row: Row) => void;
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
    const searched = searchRows(rows, visible, query);
    // Marcadas primeiro: a ordem do título da coluna de seleção.
    if (sort.id === SELECTED_SORT && selection) {
      const marked = (row: Row) => (selection.selected.has(rowKey(row)) ? 0 : 1);
      return [...searched].sort((x, y) => (sort.desc ? marked(y) - marked(x) : marked(x) - marked(y)));
    }
    const column = columns.find((c) => c.id === sort.id);
    return sortRows(searched, column, sort.desc);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- rowKey é recriada a cada desenho; o que ela lê está em rows
  }, [rows, visible, query, sort, columns, selection]);

  const selectable = useMemo(
    () => (selection ? found.filter((row) => selection.canSelect?.(row) ?? true) : []),
    [found, selection],
  );
  const allSelected = selectable.length > 0 && selectable.every((row) => selection!.selected.has(rowKey(row)));
  const someSelected = selectable.some((row) => selection!.selected.has(rowKey(row)));
  const toggleAll = () => {
    if (!selection) return;
    const next = new Set(selection.selected);
    for (const row of selectable) {
      if (allSelected) next.delete(rowKey(row));
      else next.add(rowKey(row));
    }
    selection.onChange(next);
  };
  const toggleRow = (row: Row) => {
    if (!selection) return;
    const next = new Set(selection.selected);
    const key = rowKey(row);
    if (next.has(key)) next.delete(key);
    else next.add(key);
    selection.onChange(next);
  };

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
            title="Editar colunas: ordenar, ocultar e alinhar"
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
            <span>Marque as que aparecem, escolha o lado do texto e arraste ou use as setas para mudar a ordem.</span>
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
                  <span className={styles.aligns} role="group" aria-label={`Alinhamento de ${labelOf(id)}`}>
                    {COLUMN_ALIGNS.map((align) => (
                      <button
                        key={align}
                        type="button"
                        aria-label={`${labelOf(id)} ${ALIGN_LABELS[align]}`}
                        title={`Texto ${ALIGN_LABELS[align]}`}
                        aria-pressed={alignOf(prefs, id) === align}
                        onClick={() => savePrefs(alignColumn(prefs, id, align))}
                      >
                        <AlignIcon align={align} />
                      </button>
                    ))}
                  </span>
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
              {selection && (
                <th className={styles.selectCell} aria-sort={sort.id === SELECTED_SORT ? (sort.desc ? "descending" : "ascending") : undefined}>
                  <input
                    type="checkbox"
                    aria-label="Marcar todas"
                    checked={allSelected}
                    disabled={selectable.length === 0}
                    ref={(element) => {
                      if (element) element.indeterminate = someSelected && !allSelected;
                    }}
                    onChange={toggleAll}
                  />
                  <button
                    type="button"
                    className={styles.sort}
                    aria-label="Ordenar pelas marcadas"
                    title="Marcadas primeiro"
                    aria-pressed={sort.id === SELECTED_SORT}
                    onClick={() => toggleSort(SELECTED_SORT)}
                  >
                    {sort.id === SELECTED_SORT ? (sort.desc ? "▼" : "▲") : "↕"}
                  </button>
                </th>
              )}
              {visible.map((column) => (
                <th key={column.id} data-num={column.numeric ? "" : undefined} data-align={prefs.align[column.id]} aria-sort={sort.id === column.id ? (sort.desc ? "descending" : "ascending") : undefined}>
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
                <td colSpan={visible.length + (selection ? 1 : 0)}>{query.trim() ? "Nada encontrado com essa pesquisa." : emptyText}</td>
              </tr>
            )}
            {shown.map((row) => (
              <tr
                key={rowKey(row)}
                className={onRowClick ? styles.row : undefined}
                data-tone={rowTone?.(row)}
                data-selected={selection?.selected.has(rowKey(row)) ? "" : undefined}
                data-active={activeRow !== undefined && activeRow === rowKey(row) ? "" : undefined}
                onFocus={onRowFocus ? () => onRowFocus(row) : undefined}
                onClick={
                  onRowClick || onRowFocus
                    ? () => {
                        onRowFocus?.(row);
                        onRowClick?.(row);
                      }
                    : undefined
                }
              >
                {selection && (
                  <td className={styles.selectCell}>
                    {(selection.canSelect?.(row) ?? true) && (
                      <input
                        type="checkbox"
                        aria-label={`Marcar ${selection.label(row)}`}
                        checked={selection.selected.has(rowKey(row))}
                        onClick={(event) => event.stopPropagation()}
                        onChange={() => toggleRow(row)}
                      />
                    )}
                  </td>
                )}
                {visible.map((column) => (
                  <td key={column.id} data-num={column.numeric ? "" : undefined} data-align={prefs.align[column.id]}>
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
