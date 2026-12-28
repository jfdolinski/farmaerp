"use client";

import Link from "next/link";
import {
  useEffect,
  useEffectEvent,
  useMemo,
  useRef,
  useState,
  useTransition,
  type ClipboardEvent,
  type KeyboardEvent,
  type MouseEvent,
  type PointerEvent,
} from "react";
import { flushSync } from "react-dom";
import type { ApiError, ApiResult } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import { STATUS_LABELS } from "../produtos/commercial-format";
import { PRODUCT_KINDS } from "../produtos/kinds";
import { useStoredValue } from "../shell/data-table";
import { saveSheet } from "./actions";
import styles from "./grid.module.css";
import {
  applyCells,
  buildItems,
  bySales,
  changedIds,
  changeFilter,
  clampWidth,
  COLUMN_BY_FIELD,
  COLUMNS,
  discardProducts,
  errorKey,
  fillInputs,
  filterQuery,
  fold,
  gridWindow,
  invertedPeriod,
  lockReason,
  MAX_PRODUCTS,
  NO_EDITS,
  NO_FILTERS,
  offerFor,
  PAGE_SIZES,
  parseClipboard,
  parseSheetPrefs,
  planPaste,
  rangeOf,
  rebase,
  replay,
  shownCell,
  summarize,
  toClipboard,
  type Applied,
  type Can,
  type Cell,
  type CellInput,
  type Column,
  type Edits,
  type Field,
  type Filters,
  type Lists,
  type Offer,
  type SaveError,
  type SheetPrefs,
  type SheetRow,
} from "./sheet-logic";
import { ReasonInput } from "../shell/reason-input";

const ROW = 28;
const NUMBER_WIDTH = 56;
const PAGE = 200;
/** Linhas a mais desenhadas em cima e embaixo, para a rolagem não mostrar vazio. */
const EXTRA = 8;
/** Seleção maior que isto não é copiada nem carregada de uma vez. */
const MAX_RANGE = 5000;
const MAX_OPTIONS = 100;
const number = (value: number) => value.toLocaleString("pt-BR");

/** A mesma largura em que o CSS solta a coluna do nome. */
const NARROW = 900;

const EMPTY = { value: "vazio", label: "(vazio)" };
const CURVES = [...["A", "B", "C", "D"].map((curve) => ({ value: curve, label: curve })), { value: "none", label: "Sem curva" }];
const UNSOLD = [{ value: "sem", label: "Sem venda" }];

interface PageResult {
  total: number;
  offset: number;
  items: SheetRow[];
}
/** O que já veio do servidor, para uma busca. */
interface Data {
  query: string | null;
  total: number;
  pages: ReadonlyMap<number, string[]>;
  rows: ReadonlyMap<string, SheetRow>;
}
interface Editing {
  row: SheetRow;
  column: Column;
  text: string;
  original: string;
  bar: boolean;
  /** Onde o cursor entra: posição, ou tudo selecionado. */
  caret: number | "all";
  /** Opção marcada na lista; -1 é nenhuma. */
  picked: number;
}
interface Message {
  text: string;
  error?: boolean;
}

/**
 * Junta uma página ao que já veio. A linha com mudança não salva fica com os dados de quando a mudança
 * foi feita: assim o banco percebe se outra pessoa mexeu no meio.
 */
function withPage(data: Data, query: string, page: number, result: PageResult, edits: Edits): Data {
  const dirty = new Set(changedIds(edits));
  const same = data.query === query;
  let rows = new Map(data.rows);
  if (!same) {
    // Busca nova: das linhas antigas ficam só as que têm mudança, inclusive as que o desfazer traz de volta.
    const kept = new Set(dirty);
    for (const step of [...edits.undo, ...edits.redo]) for (const change of step) kept.add(change.id);
    rows = new Map([...data.rows].filter(([id]) => kept.has(id)));
  }
  for (const item of result.items) {
    const old = dirty.has(item.id) ? rows.get(item.id) : undefined;
    // Estoque e vendido não se alteram aqui e dependem dos filtros: valem sempre os de agora.
    rows.set(item.id, old ? { ...old, stock: item.stock, sold: item.sold } : item);
  }
  const pages = new Map(same ? data.pages : []);
  pages.set(page, result.items.map((item) => item.id));
  return { query, total: result.total, pages, rows };
}

/** Produtos lidos de novo ao salvar: vêm sem o que depende dos filtros (estoque da filial e vendido). */
function withFresh(data: Data, fresh: ReadonlyMap<string, SheetRow>): Data {
  const rows = new Map(data.rows);
  for (const [id, row] of fresh) {
    const old = rows.get(id);
    rows.set(id, old ? { ...row, stock: old.stock, sold: old.sold } : row);
  }
  return { ...data, rows };
}

class LoadFailure extends Error {
  constructor(readonly error: ApiError) {
    super(error.message);
  }
}
const CONNECTION: ApiError = {
  code: "FA001",
  message: "Não foi possível carregar os produtos.",
  action: "Confira a internet e tente de novo. Se a sessão terminou, entre de novo em outra aba.",
  retryable: true,
  traceId: null,
};

async function fetchPage(query: string, page: number, signal: AbortSignal): Promise<PageResult> {
  let result: ApiResult<PageResult>;
  try {
    const response = await fetch(`/manutencao-produtos/linhas?${query}&inicio=${page * PAGE}&limite=${PAGE}`, { signal });
    result = (await response.json()) as ApiResult<PageResult>;
  } catch (error) {
    if (signal.aborted) throw error;
    throw new LoadFailure(CONNECTION);
  }
  if (!result.ok) throw new LoadFailure(result.error);
  return result.data;
}

/** Em que letra o clique caiu, para o cursor entrar ali. */
function caretAt(text: string, x: number, element: HTMLElement): number {
  const context = document.createElement("canvas").getContext("2d");
  if (!context) return text.length;
  context.font = getComputedStyle(element).font;
  for (let i = 1; i <= text.length; i += 1) {
    const before = context.measureText(text.slice(0, i - 1)).width;
    if (x < (before + context.measureText(text.slice(0, i)).width) / 2) return i - 1;
  }
  return text.length;
}

export function ProductSheet({
  userId,
  can,
  lists,
  manufacturers,
  categories,
  branches,
}: {
  userId: string;
  can: Can;
  lists: Lists;
  manufacturers: string[];
  categories: { id: string; parent_id: string | null; level: number; name: string }[];
  branches: { id: string; name: string }[];
}) {
  const [stored, store] = useStoredValue(`suri.planilha.produtos.${userId}`);
  const prefs = useMemo(() => parseSheetPrefs(stored), [stored]);
  const savePrefs = (next: SheetPrefs) => store(JSON.stringify(next));
  const [resizing, setResizing] = useState<{ id: string; width: number } | null>(null);

  const [filters, setFilters] = useState(NO_FILTERS);
  const [search, setSearch] = useState("");
  const [sort, setSort] = useState({ id: "name", desc: false });
  const [attempt, setAttempt] = useState(0);
  const [sheetPage, setSheetPage] = useState(0);
  /** Muda ao limpar os filtros: os campos de data começam de novo. */
  const [formKey, setFormKey] = useState(0);
  const [offer, setOffer] = useState<Offer | null>(null);
  const query = useMemo(() => filterQuery(filters, sort), [filters, sort]);

  const [data, setData] = useState<Data>({ query: null, total: 0, pages: new Map(), rows: new Map() });
  const [loadError, setLoadError] = useState<ApiError | null>(null);
  const [edits, setEdits] = useState<Edits>(NO_EDITS);
  /** Só os alterados: a lista de quando foi ligada, para a linha não sumir ao desfazer. */
  const [only, setOnly] = useState<string[] | null>(null);
  const [failures, setFailures] = useState<ReadonlyMap<string, SaveError>>(new Map());
  const [fresh, setFresh] = useState<ReadonlyMap<string, SheetRow>>(new Map());
  const [selection, setSelection] = useState<{ cur: Cell; ext: Cell }>({ cur: { r: 0, c: 0 }, ext: { r: 0, c: 0 } });
  const [editing, setEditing] = useState<Editing | null>(null);
  const [message, setMessage] = useState<Message | null>(null);
  const [busy, setBusy] = useState(false);
  const [confirming, setConfirming] = useState(false);
  const [saveError, setSaveError] = useState<ApiError | undefined>();
  const [saving, startSaving] = useTransition();
  const [view, setView] = useState({ first: 0, count: 30, narrow: false });

  const scroller = useRef<HTMLDivElement>(null);
  const barInput = useRef<HTMLInputElement>(null);
  const searchTimer = useRef<ReturnType<typeof setTimeout> | undefined>(undefined);
  const inFlight = useRef<{ query: string; controller: AbortController; pages: Map<number, Promise<PageResult>> } | null>(null);
  /** Fechando a edição pelo teclado: o blur que vem em seguida não confirma de novo. */
  const closing = useRef(false);
  const dragging = useRef<{ r: number; c: number; x: number } | null>(null);
  /** Depois do Esc, o Tab sai da planilha em vez de andar nela. */
  const leaving = useRef(false);
  const grid = gridWindow(data.total, prefs.rows, sheetPage);
  /** Primeira linha da grade na lista inteira. */
  const base = only ? 0 : grid.base;
  // O que vale agora, para o que continua depois de uma espera ou antes do próximo desenho.
  const latest = useRef({ data, edits, only, query, base });
  useEffect(() => {
    latest.current = { data, edits, only, query, base };
  }, [data, edits, only, query, base]);
  const soldShown = bySales(filters);

  const columns = useMemo(
    () =>
      COLUMNS.filter(
        (column) => !prefs.hidden.includes(column.id) && (column.id !== "stock" || can.stock) && (column.id !== "sold" || soldShown),
      ).map((column) => ({
        ...column,
        width: resizing?.id === column.id ? resizing.width : (prefs.widths[column.id] ?? column.width),
      })),
    [prefs, can.stock, soldShown, resizing],
  );
  const lefts = useMemo(() => {
    const result: number[] = [];
    let left = NUMBER_WIDTH;
    for (const column of columns) {
      result.push(left);
      left += column.width;
    }
    result.push(left);
    return result;
  }, [columns]);
  const template = `${NUMBER_WIDTH}px ${columns.map((column) => `${column.width}px`).join(" ")}`;
  const totalWidth = lefts[columns.length];

  const current = data.query === query;
  const rowCount = only ? only.length : grid.count;
  const clampCell = (cell: Cell): Cell => ({
    r: Math.min(Math.max(cell.r, 0), Math.max(rowCount - 1, 0)),
    c: Math.min(Math.max(cell.c, 0), columns.length - 1),
  });
  const cur = clampCell(selection.cur);
  const ext = clampCell(selection.ext);
  const range = rangeOf(cur, ext);
  const rowAt = (r: number): SheetRow | undefined => {
    const id = only ? only[r] : data.pages.get(Math.floor((base + r) / PAGE))?.[(base + r) % PAGE];
    return id === undefined ? undefined : data.rows.get(id);
  };
  const curRow = rowAt(cur.r);
  const curColumn = columns[cur.c];
  const changed = useMemo(() => changedIds(edits), [edits]);
  const invalidCount = useMemo(() => [...edits.cells.values()].filter((edit) => edit.error !== undefined).length, [edits]);

  // ---- Carregar -------------------------------------------------------------------

  const loadPage = (page: number): Promise<PageResult> => {
    if (inFlight.current?.query !== query) {
      inFlight.current?.controller.abort();
      inFlight.current = { query, controller: new AbortController(), pages: new Map() };
    }
    const flight = inFlight.current;
    const running = flight.pages.get(page);
    if (running) return running;
    const job = fetchPage(query, page, flight.controller.signal)
      .then((result) => {
        if (!flight.controller.signal.aborted) {
          latest.current.data = withPage(latest.current.data, query, page, result, latest.current.edits);
          setData(latest.current.data);
          setLoadError(null);
        }
        return result;
      })
      .finally(() => flight.pages.delete(page));
    flight.pages.set(page, job);
    return job;
  };
  const showLoadError = (error: unknown) => {
    if (error instanceof LoadFailure) setLoadError(error.error);
  };

  const startQuery = useEffectEvent(() => {
    loadPage(0)
      .then(() => {
        setSelection((s) => ({ cur: { r: 0, c: s.cur.c }, ext: { r: 0, c: s.cur.c } }));
        scroller.current?.scrollTo({ top: 0 });
        // Abriu a tela: as setas já andam na planilha (quem está digitando na busca continua nela).
        if (document.activeElement === document.body) scroller.current?.focus({ preventScroll: true });
      })
      .catch(showLoadError);
  });
  useEffect(() => startQuery(), [query, attempt]);
  useEffect(
    () => () => {
      // A tela pode voltar a aparecer (o Next a guarda escondida): o pedido cancelado não pode ser reaproveitado.
      inFlight.current?.controller.abort();
      inFlight.current = null;
    },
    [],
  );

  const first = Math.max(view.first - EXTRA, 0);
  const last = Math.min(view.first + view.count + EXTRA, rowCount);
  const loadVisible = useEffectEvent((from: number, to: number) => {
    if (only || !current) return;
    for (let page = Math.floor((base + from) / PAGE); page * PAGE < base + to; page += 1) {
      if (!data.pages.has(page)) loadPage(page).catch(showLoadError);
    }
  });
  useEffect(() => {
    // Rolando depressa, espera parar para não pedir as páginas do caminho.
    const timer = setTimeout(() => loadVisible(first, last), 70);
    return () => clearTimeout(timer);
  }, [first, last, base, data, only]);

  /** As linhas do intervalo que já estão aqui; null se falta alguma. */
  const loadedRows = (r1: number, r2: number): SheetRow[] | null => {
    const now = latest.current;
    const rows: SheetRow[] = [];
    for (let r = r1; r <= r2; r += 1) {
      const at = now.base + r;
      const id = now.only ? now.only[r] : now.data.pages.get(Math.floor(at / PAGE))?.[at % PAGE];
      const row = id === undefined ? undefined : now.data.rows.get(id);
      if (!row) return null;
      rows.push(row);
    }
    return rows;
  };
  /** As linhas do intervalo, buscando as que faltam. */
  const rowsIn = async (r1: number, r2: number): Promise<SheetRow[] | null> => {
    setBusy(true);
    setMessage({ text: "Carregando as linhas..." });
    try {
      const missing: number[] = [];
      for (let page = Math.floor((base + r1) / PAGE); page * PAGE <= base + r2; page += 1) if (!latest.current.data.pages.has(page)) missing.push(page);
      for (let i = 0; i < missing.length; i += 3) await Promise.all(missing.slice(i, i + 3).map(loadPage));
      setMessage(null);
      return loadedRows(r1, r2);
    } catch (error) {
      setMessage({ text: "Não foi possível carregar todas as linhas da seleção. Tente de novo.", error: true });
      showLoadError(error);
      return null;
    } finally {
      setBusy(false);
    }
  };

  // ---- Andar ----------------------------------------------------------------------

  const reveal = (cell: Cell) => {
    const box = scroller.current;
    if (!box) return;
    const y = cell.r * ROW;
    if (y < box.scrollTop) box.scrollTop = y;
    else if (y + 2 * ROW > box.scrollTop + box.clientHeight) box.scrollTop = y + 2 * ROW - box.clientHeight;
    // A coluna do nome parada cobre o começo das outras.
    const fixed = NUMBER_WIDTH + (view.narrow ? 0 : columns[0].width);
    if (cell.c === 0 && !view.narrow) return;
    if (lefts[cell.c] < box.scrollLeft + fixed) box.scrollLeft = lefts[cell.c] - fixed;
    else if (lefts[cell.c + 1] > box.scrollLeft + box.clientWidth) box.scrollLeft = Math.min(lefts[cell.c + 1] - box.clientWidth, lefts[cell.c] - fixed);
  };
  const focusGrid = () => scroller.current?.focus({ preventScroll: true });
  const moveTo = (cell: Cell, extend = false): Cell => {
    const target = clampCell(cell);
    setSelection((s) => ({ cur: extend ? s.cur : target, ext: target }));
    reveal(target);
    return target;
  };

  // ---- Alterar --------------------------------------------------------------------

  const commit = (next: Edits) => {
    latest.current.edits = next;
    setEdits(next);
    setOffer(null);
  };
  const apply = (inputs: CellInput[]): Applied => {
    const result = applyCells(latest.current.edits, inputs, lists, can);
    if (result.refused) {
      setMessage({ text: `São até ${MAX_PRODUCTS} produtos alterados por vez, e esta mudança passaria disso. Salve o que já fez e continue.`, error: true });
      return result;
    }
    if (result.changed > 0) {
      commit(result.edits);
      // O erro que o servidor apontou na célula vale só até ela mudar.
      setFailures((old) => {
        if (old.size === 0) return old;
        const next = new Map(old);
        for (const { row, column } of inputs) next.delete(errorKey(row.id, column.field ?? null));
        return next;
      });
    }
    return result;
  };
  const report = ({ refused, changed: count, locked, invalid }: Applied, extra = "") => {
    if (refused) return;
    const parts = [
      count === 1 ? "1 célula alterada." : `${number(count)} células alteradas.`,
      locked > 0 ? `${number(locked)} travada(s) ficaram como estavam.` : "",
      invalid > 0 ? `${number(invalid)} com valor que não serve: veja em vermelho.` : "",
      extra,
    ];
    setMessage({ text: parts.filter(Boolean).join(" "), error: invalid > 0 || extra !== "" });
  };
  /** Muda todas as células editáveis da seleção, num passo só. */
  const changeSelection = async (textOf: (row: SheetRow, column: Column, rows: SheetRow[]) => string) => {
    const { r1, r2, c1, c2 } = range;
    if (busy || saving || rowCount === 0) return;
    const targets = columns.slice(c1, c2 + 1).filter((column) => column.field);
    if (targets.length === 0) {
      setMessage({ text: "Esta coluna é só para consulta.", error: true });
      return;
    }
    if (r2 - r1 + 1 > MAX_RANGE) {
      setMessage({ text: `Selecione até ${number(MAX_RANGE)} linhas por vez.`, error: true });
      return;
    }
    const rows = loadedRows(r1, r2) ?? (await rowsIn(r1, r2));
    if (rows) report(apply(rows.flatMap((row) => targets.map((column) => ({ row, column, text: textOf(row, column, rows) })))));
  };
  const clearSelection = () => changeSelection(() => "");
  const fillDown = () => {
    if (range.r1 === range.r2) return;
    void changeSelection((_row, column, rows) => shownCell(rows[0], column, latest.current.edits, lists).text);
  };
  /** Aceitou a sugestão: o valor que acabou de entrar vai para as outras linhas da grade, num passo só. */
  const fillAll = async (accepted: Offer, onlyEmpty: boolean) => {
    if (busy || saving || rowCount === 0) return;
    if (rowCount > (onlyEmpty ? MAX_RANGE : MAX_PRODUCTS)) {
      setMessage({
        text: `São até ${number(MAX_PRODUCTS)} produtos alterados por vez, e a grade tem ${number(rowCount)}. Filtre mais ou diminua as linhas na grade.`,
        error: true,
      });
      return;
    }
    const rows = loadedRows(0, rowCount - 1) ?? (await rowsIn(0, rowCount - 1));
    if (rows) report(apply(fillInputs(rows, accepted, onlyEmpty, latest.current.edits, lists)));
    focusGrid();
  };
  const step = (direction: "undo" | "redo") => {
    if (saving || busy) return;
    commit(replay(latest.current.edits, direction));
    setMessage(null);
  };

  // ---- Editar uma célula ----------------------------------------------------------

  const suggestions = (column: Column): string[] | null =>
    column.type === "list" ? (lists[column.field as Field] ?? []).map((option) => option.label) : column.field === "ownManufacturer" ? manufacturers : null;
  const options = useMemo(() => {
    if (!editing) return null;
    const all = suggestions(editing.column);
    if (!all) return null;
    const typed = fold(editing.text);
    // Sem digitar nada, a lista inteira; digitando, o que combina com cada palavra.
    const words = editing.text === editing.original ? [] : typed.split(" ").filter(Boolean);
    return all.filter((label) => words.every((word) => fold(label).includes(word))).slice(0, MAX_OPTIONS);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- suggestions só depende das listas da tela, que não mudam
  }, [editing, lists, manufacturers]);

  /** Abre a edição da célula. `typed` vazio começa do zero (a letra apertada entra em seguida). */
  const edit = (cell: Cell, how: { typed?: string; caret?: number; bar?: boolean } = {}): boolean => {
    const row = rowAt(cell.r);
    const column = columns[cell.c];
    if (!row || !column || saving || busy) return false;
    const reason = lockReason(row, column, can);
    if (reason) {
      setMessage({ text: reason, error: true });
      return false;
    }
    const shown = shownCell(row, column, edits, lists).text;
    setMessage(null);
    setEditing({
      row,
      column,
      text: how.typed ?? shown,
      original: shown,
      bar: how.bar ?? false,
      caret: how.typed === undefined && column.type !== "text" ? "all" : (how.caret ?? shown.length),
      picked: -1,
    });
    return true;
  };
  const typing = (text: string) => {
    if (!editing) return;
    // Numa lista, a primeira opção que combina já fica marcada: Enter escolhe.
    setEditing({ ...editing, text, picked: editing.column.type === "list" && text.trim() !== "" ? 0 : -1 });
  };
  /** Mudou uma célula: oferece o mesmo valor para as outras linhas. */
  const suggest = (row: SheetRow, column: Column) => {
    if (rowCount > 1) setOffer(offerFor(column, shownCell(row, column, latest.current.edits, lists).text));
  };
  const closeEditing = (save: boolean, chosen?: string) => {
    if (!editing) return;
    setEditing(null);
    if (!save) return;
    const picked = chosen ?? (editing.picked >= 0 ? options?.[editing.picked] : undefined);
    const result = apply([{ row: editing.row, column: editing.column, text: picked ?? editing.text }]);
    if (result.invalid > 0) report(result);
    else if (result.changed > 0) suggest(editing.row, editing.column);
  };
  /** Fecha a edição e devolve o foco à planilha, sem o blur confirmar outra vez. */
  const finishEditing = (save: boolean, chosen?: string) => {
    closing.current = true;
    closeEditing(save, chosen);
    focusGrid();
    closing.current = false;
  };
  const onEditorKey = (event: KeyboardEvent<HTMLInputElement>) => {
    event.stopPropagation();
    if (!editing || event.nativeEvent.isComposing) return;
    if (event.key === "Escape") {
      event.preventDefault();
      finishEditing(false);
    } else if (event.key === "Enter" || event.key === "Tab") {
      event.preventDefault();
      finishEditing(true);
      const back = event.shiftKey ? -1 : 1;
      moveTo(event.key === "Enter" ? { r: cur.r + back, c: cur.c } : { r: cur.r, c: cur.c + back });
    } else if (event.key === "ArrowDown" || event.key === "ArrowUp") {
      event.preventDefault();
      const by = event.key === "ArrowDown" ? 1 : -1;
      if (options && options.length > 0) {
        setEditing({ ...editing, picked: Math.min(Math.max(editing.picked + by, 0), options.length - 1) });
      } else if (!editing.bar) {
        // Confirma e já abre a linha vizinha, para corrigir uma lista em sequência.
        finishEditing(true);
        const target = moveTo({ r: cur.r + by, c: cur.c });
        if (target.r !== cur.r) edit(target);
      }
    } else if (event.key.toLowerCase() === "s" && (event.ctrlKey || event.metaKey)) {
      event.preventDefault();
      finishEditing(true);
      openSave();
    }
  };

  const measure = useEffectEvent(() => {
    const box = scroller.current;
    if (!box) return;
    const next = {
      first: Math.floor(box.scrollTop / ROW),
      count: Math.ceil(Math.min(box.clientHeight, window.innerHeight) / ROW),
      narrow: window.innerWidth <= NARROW,
    };
    setView((old) => (old.first === next.first && old.count === next.count && old.narrow === next.narrow ? old : next));
    // Rolou para longe da célula em edição: confirma, porque ela sai da página.
    if (editing && !editing.bar && (cur.r < next.first - EXTRA || cur.r >= next.first + next.count + EXTRA)) closeEditing(true);
  });
  useEffect(() => {
    const box = scroller.current;
    if (!box) return;
    const observer = new ResizeObserver(() => measure());
    observer.observe(box);
    const onScroll = () => measure();
    box.addEventListener("scroll", onScroll, { passive: true });
    return () => {
      observer.disconnect();
      box.removeEventListener("scroll", onScroll);
    };
  }, []);

  // ---- Teclado --------------------------------------------------------------------

  const onGridKey = (event: KeyboardEvent<HTMLDivElement>) => {
    if (event.target !== scroller.current) return;
    const wasLeaving = leaving.current;
    leaving.current = event.key === "Escape" || (wasLeaving && event.key === "Shift");
    if (event.key === "Tab" && wasLeaving) return;
    const from = event.shiftKey ? ext : cur;
    const go = (r: number, c: number) => {
      event.preventDefault();
      moveTo({ r, c }, event.shiftKey);
    };
    const lastRow = rowCount - 1;
    const lastColumn = columns.length - 1;
    if (event.ctrlKey || event.metaKey) {
      const actions: Record<string, () => void> = {
        a: () => setSelection({ cur: { r: 0, c: 0 }, ext: { r: lastRow, c: lastColumn } }),
        d: fillDown,
        z: () => step(event.shiftKey ? "redo" : "undo"),
        y: () => step("redo"),
        home: () => moveTo({ r: 0, c: 0 }, event.shiftKey),
        end: () => moveTo({ r: lastRow, c: lastColumn }, event.shiftKey),
        arrowup: () => moveTo({ r: 0, c: from.c }, event.shiftKey),
        arrowdown: () => moveTo({ r: lastRow, c: from.c }, event.shiftKey),
        arrowleft: () => moveTo({ r: from.r, c: 0 }, event.shiftKey),
        arrowright: () => moveTo({ r: from.r, c: lastColumn }, event.shiftKey),
      };
      const action = event.altKey ? undefined : actions[event.key.toLowerCase()];
      if (action) {
        event.preventDefault();
        action();
      }
      return;
    }
    const jump = Math.max(view.count - 2, 1);
    switch (event.key) {
      case "ArrowUp":
        return go(from.r - 1, from.c);
      case "ArrowDown":
        return go(from.r + 1, from.c);
      case "ArrowLeft":
        return go(from.r, from.c - 1);
      case "ArrowRight":
        return go(from.r, from.c + 1);
      case "PageUp":
        return go(from.r - jump, from.c);
      case "PageDown":
        return go(from.r + jump, from.c);
      case "Home":
        return go(from.r, 0);
      case "End":
        return go(from.r, lastColumn);
      case "Tab":
      case "Enter": {
        event.preventDefault();
        const by = event.shiftKey ? -1 : 1;
        moveTo(event.key === "Tab" ? { r: cur.r, c: cur.c + by } : { r: cur.r + by, c: cur.c });
        return;
      }
      case "F2":
        event.preventDefault();
        edit(cur);
        return;
      case "Delete":
        event.preventDefault();
        void clearSelection();
        return;
      case "Backspace":
        event.preventDefault();
        edit(cur, { typed: "" });
        return;
      default:
    }
    // Letra, número ou acento: a célula abre vazia já com o foco, e a própria tecla entra nela.
    if ((event.key.length === 1 && !event.altKey) || event.key === "Dead" || event.key === "Process") {
      let opened = false;
      flushSync(() => {
        opened = edit(cur, { typed: "" });
      });
      if (!opened) event.preventDefault();
    }
  };

  // ---- Copiar e colar -------------------------------------------------------------

  const onCopy = (event: ClipboardEvent<HTMLDivElement>, cut: boolean) => {
    if (event.target !== scroller.current || rowCount === 0) return;
    event.preventDefault();
    const { r1, r2, c1, c2 } = range;
    if (r2 - r1 + 1 > MAX_RANGE) {
      setMessage({ text: `Selecione até ${number(MAX_RANGE)} linhas para copiar.`, error: true });
      return;
    }
    const text = (rows: SheetRow[]) =>
      toClipboard(
        rows.map((row) =>
          columns.slice(c1, c2 + 1).map((column) => (column.id === "barcode" ? (row.barcode ?? "") : shownCell(row, column, latest.current.edits, lists).text)),
        ),
      );
    const done = () => {
      setMessage({ text: r1 === r2 ? "1 linha copiada." : `${number(r2 - r1 + 1)} linhas copiadas.` });
      if (cut) void clearSelection();
    };
    const rows = loadedRows(r1, r2);
    if (rows) {
      event.clipboardData.setData("text/plain", text(rows));
      done();
      return;
    }
    // Seleção que ainda não veio do servidor: busca e copia em seguida.
    void rowsIn(r1, r2).then(async (loaded) => {
      if (!loaded) return;
      try {
        await navigator.clipboard.writeText(text(loaded));
        done();
      } catch {
        setMessage({ text: "As linhas foram carregadas. Copie de novo.", error: true });
      }
    });
  };

  const onPaste = async (event: ClipboardEvent<HTMLDivElement>) => {
    if (event.target !== scroller.current) return;
    event.preventDefault();
    if (busy || saving) return;
    const plan = planPaste(parseClipboard(event.clipboardData.getData("text/plain")), range, rowCount, columns.length);
    if (!plan) return;
    const { r1, r2, c1, c2 } = plan.range;
    if (r2 - r1 + 1 > MAX_RANGE) {
      setMessage({ text: `Cole até ${number(MAX_RANGE)} linhas por vez.`, error: true });
      return;
    }
    const rows = loadedRows(r1, r2) ?? (await rowsIn(r1, r2));
    if (!rows) return;
    const result = apply(rows.flatMap((row, i) => columns.slice(c1, c2 + 1).map((column, j) => ({ row, column, text: plan.at(r1 + i, c1 + j) }))));
    report(result, plan.dropped > 0 ? `${number(plan.dropped)} linha(s) ficaram de fora, além do fim da lista.` : "");
    if (!result.refused) setSelection({ cur: { r: r1, c: c1 }, ext: { r: r2, c: c2 } });
    if (r1 === r2 && c1 === c2 && result.changed > 0 && result.invalid === 0) suggest(rows[0], columns[c1]);
  };

  // ---- Mouse ----------------------------------------------------------------------

  const cellFrom = (target: EventTarget): { cell: Cell; element: HTMLElement } | null => {
    const element = (target as HTMLElement).closest<HTMLElement>("[data-c]");
    return element ? { cell: { r: Number(element.dataset.r), c: Number(element.dataset.c) }, element } : null;
  };
  const onMouseDown = (event: MouseEvent<HTMLDivElement>) => {
    if (event.button !== 0 || (event.target as HTMLElement).closest("input")) return;
    const line = (event.target as HTMLElement).closest<HTMLElement>("[data-line]");
    const hit = cellFrom(event.target);
    if (!line && !hit) return;
    event.preventDefault();
    finishEditing(true);
    leaving.current = false;
    if (line) {
      const r = Number(line.dataset.line);
      setSelection((s) => ({ cur: { r: event.shiftKey ? s.cur.r : r, c: 0 }, ext: { r, c: columns.length - 1 } }));
      return;
    }
    if (!hit) return;
    const { cell, element } = hit;
    setSelection((s) => ({ cur: event.shiftKey ? s.cur : cell, ext: cell }));
    dragging.current = { ...cell, x: event.shiftKey ? NaN : event.clientX - element.getBoundingClientRect().left - 7 };
  };
  const onMouseOver = (event: MouseEvent<HTMLDivElement>) => {
    if (!dragging.current || event.buttons !== 1) return;
    const hit = cellFrom(event.target);
    if (hit) setSelection((s) => ({ ...s, ext: hit.cell }));
  };
  // Clique simples numa célula editável já edita, com o cursor onde clicou; arrastando, vira seleção.
  const onMouseUp = useEffectEvent(() => {
    const start = dragging.current;
    dragging.current = null;
    if (!start || Number.isNaN(start.x) || ext.r !== start.r || ext.c !== start.c || cur.r !== start.r || cur.c !== start.c) return;
    if (!curRow || lockReason(curRow, curColumn, can) || !scroller.current) return;
    edit(cur, { caret: caretAt(shownCell(curRow, curColumn, edits, lists).text, start.x, scroller.current) });
  });
  useEffect(() => {
    const up = () => onMouseUp();
    document.addEventListener("mouseup", up);
    return () => document.removeEventListener("mouseup", up);
  }, []);

  const startResize = (event: PointerEvent<HTMLSpanElement>, column: Column) => {
    event.preventDefault();
    event.stopPropagation();
    const handle = event.currentTarget;
    const from = event.clientX;
    handle.setPointerCapture(event.pointerId);
    let width = column.width;
    const move = (e: globalThis.PointerEvent) => {
      width = clampWidth(column.width + e.clientX - from);
      setResizing({ id: column.id, width });
    };
    const end = () => {
      handle.removeEventListener("pointermove", move);
      handle.removeEventListener("pointerup", end);
      handle.removeEventListener("pointercancel", end);
      setResizing(null);
      if (width !== column.width) savePrefs({ ...prefs, widths: { ...prefs.widths, [column.id]: width } });
    };
    handle.addEventListener("pointermove", move);
    handle.addEventListener("pointerup", end);
    handle.addEventListener("pointercancel", end);
  };

  // ---- Sair com mudanças ----------------------------------------------------------

  const pending = changed.length > 0;
  useEffect(() => {
    if (!pending) return;
    const question = "Há mudanças na planilha que ainda não foram salvas. Sair e perder essas mudanças?";
    const unload = (event: BeforeUnloadEvent) => event.preventDefault();
    // O menu e os links trocam de tela sem recarregar: o aviso do navegador não aparece.
    const click = (event: globalThis.MouseEvent) => {
      const link = (event.target as HTMLElement).closest?.("a[href]");
      if (!link || link.getAttribute("target") === "_blank" || event.ctrlKey || event.metaKey || event.shiftKey) return;
      if (window.confirm(question)) return;
      event.preventDefault();
      event.stopPropagation();
    };
    // Voltar do navegador, onde ele deixa impedir.
    const navigation = (window as { navigation?: EventTarget }).navigation;
    const traverse = (event: Event) => {
      if ((event as { navigationType?: string }).navigationType === "traverse" && event.cancelable && !window.confirm(question)) event.preventDefault();
    };
    window.addEventListener("beforeunload", unload);
    window.addEventListener("click", click, true);
    navigation?.addEventListener("navigate", traverse);
    return () => {
      window.removeEventListener("beforeunload", unload);
      window.removeEventListener("click", click, true);
      navigation?.removeEventListener("navigate", traverse);
    };
  }, [pending]);

  // ---- Salvar ---------------------------------------------------------------------

  const showChanged = (on: boolean) => {
    setOnly(on ? changedIds(latest.current.edits) : null);
    setSelection((s) => ({ cur: { r: 0, c: s.cur.c }, ext: { r: 0, c: s.cur.c } }));
    scroller.current?.scrollTo({ top: 0 });
  };
  /** Vai até a célula de um produto alterado; se ele não está na lista de agora, mostra só os alterados. */
  const goTo = (id: string, field: Field | null) => {
    const c = Math.max(columns.findIndex((column) => column.field === field), 0);
    let r = only ? only.indexOf(id) : -1;
    if (!only) for (const [page, ids] of data.pages) if (ids.includes(id)) r = page * PAGE + ids.indexOf(id) - base;
    // Fora da lista ou em outra página da grade.
    if (r < 0 || r >= rowCount) {
      const ids = changedIds(edits);
      setOnly(ids);
      r = Math.max(ids.indexOf(id), 0);
    }
    setSelection({ cur: { r, c }, ext: { r, c } });
    // A lista pode ter acabado de trocar: rola depois do desenho.
    requestAnimationFrame(() => {
      reveal({ r, c });
      focusGrid();
    });
  };
  function openSave() {
    if (saving || busy || confirming) return;
    const now = latest.current.edits;
    if (now.cells.size === 0) {
      setMessage({ text: "Não há mudanças para salvar." });
      return;
    }
    const wrong = [...now.cells.values()].find((e) => e.error !== undefined);
    if (wrong) {
      setMessage({ text: "Corrija as células em vermelho antes de salvar.", error: true });
      goTo(wrong.id, wrong.field);
      return;
    }
    setSaveError(undefined);
    setConfirming(true);
  }
  const onSaveKey = useEffectEvent((event: globalThis.KeyboardEvent) => {
    if (event.key.toLowerCase() !== "s" || (!event.ctrlKey && !event.metaKey) || event.defaultPrevented) return;
    event.preventDefault();
    openSave();
  });
  useEffect(() => {
    const listener = (event: globalThis.KeyboardEvent) => onSaveKey(event);
    document.addEventListener("keydown", listener);
    return () => document.removeEventListener("keydown", listener);
  }, []);

  // Com o resumo aberto o resto da tela não recebe foco: ele volta à planilha depois que o resumo sai.
  const wasConfirming = useRef(false);
  useEffect(() => {
    if (wasConfirming.current && !confirming) scroller.current?.focus({ preventScroll: true });
    wasConfirming.current = confirming;
  }, [confirming]);

  const save = (reason: string) =>
    startSaving(async () => {
      let result: Awaited<ReturnType<typeof saveSheet>>;
      try {
        result = await saveSheet(buildItems(latest.current.edits, latest.current.data.rows), reason);
      } catch {
        result = { ok: false, error: { ...CONNECTION, message: "Não foi possível confirmar se as mudanças foram salvas." } };
      }
      if (!result.ok) {
        const expired = result.error.code === "FA402" || result.error.code === "FA403";
        setSaveError(
          expired ? { ...result.error, action: "Suas mudanças continuam na tela. Entre de novo em outra aba e salve outra vez aqui." } : result.error,
        );
        return;
      }
      const { saved, errors, rows } = result.data;
      const updated = new Map(rows.map((row) => [row.id, row]));
      setConfirming(false);
      if (errors.length > 0) {
        setFailures(new Map(errors.map((error) => [errorKey(error.product_id, error.field), error])));
        setFresh(updated);
        setMessage({ text: "Nada foi salvo: há erros para corrigir. Suas mudanças continuam na tela.", error: true });
        return;
      }
      latest.current.data = withFresh(latest.current.data, updated);
      setData(latest.current.data);
      commit(NO_EDITS);
      setFailures(new Map());
      setFresh(new Map());
      setOnly(null);
      setMessage({ text: saved === 1 ? "1 produto salvo." : `${number(saved)} produtos salvos.` });
    });

  const takeFresh = () => {
    latest.current.data = withFresh(latest.current.data, fresh);
    setData(latest.current.data);
    commit(rebase(latest.current.edits, fresh));
    setFailures(new Map([...failures].filter(([, failure]) => !fresh.has(failure.product_id))));
    setFresh(new Map());
    setMessage({ text: "Produtos atualizados com o que está gravado agora. Suas mudanças continuam: confira e salve de novo." });
    focusGrid();
  };
  const dropFailed = () => {
    const ids = new Set([...failures.values()].map((failure) => failure.product_id));
    commit(discardProducts(latest.current.edits, ids));
    setFailures(new Map());
    setMessage({ text: "As mudanças dos produtos com erro foram descartadas. Ctrl+Z traz de volta." });
    focusGrid();
  };
  const discardAll = () => {
    if (!window.confirm(`Descartar as mudanças de ${number(changed.length)} produto(s), ainda não salvas?`)) return;
    commit(NO_EDITS);
    setFailures(new Map());
    setFresh(new Map());
    setOnly(null);
    setMessage(null);
    focusGrid();
  };

  // ---- Desenho --------------------------------------------------------------------

  /** Vai a uma página da grade, sem o "só os alterados". */
  const goToPage = (page: number) => {
    setOnly(null);
    setOffer(null);
    setSheetPage(page);
    setSelection((s) => ({ cur: { r: 0, c: s.cur.c }, ext: { r: 0, c: s.cur.c } }));
    scroller.current?.scrollTo({ top: 0 });
  };
  const setFilter = (key: keyof Filters, value: string) => {
    goToPage(0);
    setFilters((old) => changeFilter(old, key, value));
  };
  const clearFilters = () => {
    clearTimeout(searchTimer.current);
    goToPage(0);
    setSearch("");
    setFilters(NO_FILTERS);
    setFormKey((n) => n + 1);
  };
  const changeSort = (id: string, desc: boolean) => {
    goToPage(0);
    setSort({ id, desc });
  };
  const childrenOf = (parent: string) => categories.filter((item) => item.parent_id === parent).map(({ id, name }) => ({ value: id, label: name }));
  const categoryOptions = childrenOf(filters.departamento);
  const subcategories = childrenOf(filters.categoria);
  const wrongPeriod = invertedPeriod(filters);
  const filtered = search !== "" || Object.values(filters).some(Boolean);
  const sortColumns = COLUMNS.filter((column) => (column.id !== "stock" || can.stock) && (column.id !== "sold" || soldShown));
  const sortShown = sortColumns.some((column) => column.sort === sort.id) ? sort.id : "name";

  // Quantas linhas a sugestão alcança; conta as vazias só quando todas já estão aqui.
  let empties: number | null = null;
  if (offer && rowCount <= MAX_PRODUCTS) {
    empties = 0;
    for (let r = 0; r < rowCount && empties !== null; r += 1) {
      const row = rowAt(r);
      if (!row) empties = null;
      else if (shownCell(row, offer.column, edits, lists).text === "") empties += 1;
    }
  }
  const failureOf = (row: SheetRow, column: Column) => (column.field ? failures.get(errorKey(row.id, column.field)) : undefined);
  const failureText = (failure: SaveError) => `${failure.message} ${failure.action} (${failure.code})`;

  const shownNow = curRow && curColumn ? shownCell(curRow, curColumn, edits, lists) : null;
  const curFailure = curRow && curColumn ? (failureOf(curRow, curColumn) ?? failures.get(errorKey(curRow.id, null))) : undefined;
  const curLock = curRow && curColumn ? lockReason(curRow, curColumn, can) : null;
  const curProblem = shownNow?.edit?.error ?? (curFailure ? failureText(curFailure) : undefined);
  const note = curProblem ?? (curLock || (shownNow?.inherited ? "Vem do Catálogo. Preencha para usar um valor só deste produto." : ""));

  const editorProps = (input: Editing) => ({
    value: input.text,
    maxLength: 400,
    autoComplete: "off",
    spellCheck: false,
    // O banco grava nome e fabricante em maiúscula; lista e número ficam como digitados.
    ...(input.column.type === "text" ? {} : { "data-keep-case": "" }),
    ...(options
      ? {
          role: "combobox",
          "aria-expanded": options.length > 0,
          "aria-controls": "planilha-opcoes",
          "aria-autocomplete": "list" as const,
          "aria-activedescendant": input.picked >= 0 ? `planilha-opcao-${input.picked}` : undefined,
        }
      : {}),
  });

  const lines = [];
  for (let r = first; r < last; r += 1) {
    const row = rowAt(r);
    const inRows = r >= range.r1 && r <= range.r2;
    const rowFailure = row ? failures.get(errorKey(row.id, null)) : undefined;
    lines.push(
      <div key={r} role="row" aria-rowindex={base + r + 2} className={styles.row} style={{ gridTemplateColumns: template }}>
        <div
          role="rowheader"
          data-line={r}
          title={rowFailure && failureText(rowFailure)}
          className={`${styles.number} ${inRows ? styles.numberRange : ""} ${rowFailure ? styles.numberError : ""}`}
        >
          {base + r + 1}
        </div>
        {columns.map((column, c) => {
          const isCurrent = r === cur.r && c === cur.c;
          const inRange = inRows && c >= range.c1 && c <= range.c2;
          const shown = row ? shownCell(row, column, edits, lists) : null;
          const lock = row ? lockReason(row, column, can) : null;
          const failure = row ? failureOf(row, column) : undefined;
          const problem = shown?.edit?.error ?? (failure && failureText(failure));
          const open = isCurrent && editing !== null && !editing.bar;
          return (
            <div
              key={column.id}
              id={isCurrent ? "planilha-atual" : undefined}
              role="gridcell"
              aria-colindex={c + 2}
              aria-selected={inRange}
              aria-readonly={lock !== null}
              aria-invalid={problem ? true : undefined}
              data-r={r}
              data-c={c}
              title={problem ?? (column.field && lock ? lock : undefined)}
              className={[
                styles.cell,
                c === 0 && styles.frozen,
                column.numeric && styles.numeric,
                lock !== null && styles.locked,
                shown?.inherited && styles.inherited,
                shown?.edit && styles.dirty,
                problem && styles.invalid,
                inRange && styles.inRange,
                isCurrent && styles.current,
              ]
                .filter(Boolean)
                .join(" ")}
            >
              {open ? (
                <input
                  {...editorProps(editing)}
                  autoFocus
                  aria-label={`${column.label} de ${editing.row.name}`}
                  onFocus={(event) => {
                    if (editing.caret === "all") event.currentTarget.select();
                    else event.currentTarget.setSelectionRange(editing.caret, editing.caret);
                  }}
                  onChange={(event) => typing(event.currentTarget.value)}
                  onKeyDown={onEditorKey}
                  onBlur={() => {
                    if (!closing.current) closeEditing(true);
                  }}
                />
              ) : (
                shown?.text
              )}
            </div>
          );
        })}
      </div>,
    );
  }

  const optionsAbove = cur.r - view.first > view.count / 2;
  const failureList = [...failures.values()];
  const summary = confirming ? summarize(edits, data.rows, lists) : null;

  return (
    <div className={styles.sheet}>
      <h1>Manutenção de produtos</h1>
      <div className={styles.toolbar} role="search">
        <label className={styles.search}>
          Buscar
          <input
            type="search"
            value={search}
            placeholder="Nome, código, código de barras, princípio ativo ou fabricante"
            onChange={(event) => {
              const value = event.currentTarget.value;
              setSearch(value);
              clearTimeout(searchTimer.current);
              searchTimer.current = setTimeout(() => setFilter("q", value.trim().slice(0, 200)), 300);
            }}
          />
        </label>
        {branches.length > 1 && (
          <FilterSelect label="Filial" all="Todas" value={filters.filial} options={branches.map(({ id, name }) => ({ value: id, label: name }))} onChange={(value) => setFilter("filial", value)} />
        )}
        <FilterSelect
          label="Fabricante"
          value={filters.fabricante}
          options={[EMPTY, ...manufacturers.map((name) => ({ value: name, label: name }))]}
          onChange={(value) => setFilter("fabricante", value)}
        />
        <FilterSelect
          label="Departamento"
          value={filters.departamento}
          options={[EMPTY, ...categories.filter((item) => item.level === 1).map(({ id, name }) => ({ value: id, label: name }))]}
          onChange={(value) => setFilter("departamento", value)}
        />
        <FilterSelect label="Categoria" all="Todas" value={filters.categoria} options={categoryOptions} disabled={categoryOptions.length === 0} onChange={(value) => setFilter("categoria", value)} />
        <FilterSelect label="Subcategoria" all="Todas" value={filters.subcategoria} options={subcategories} disabled={subcategories.length === 0} onChange={(value) => setFilter("subcategoria", value)} />
        <FilterSelect label="Tipo" value={filters.tipo} options={PRODUCT_KINDS} onChange={(value) => setFilter("tipo", value)} />
        <FilterSelect
          label="Status da rede"
          value={filters.situacao}
          options={Object.entries(STATUS_LABELS).map(([value, label]) => ({ value, label }))}
          onChange={(value) => setFilter("situacao", value)}
        />
        <FilterSelect label="Curva ABC" all="Todas" value={filters.curva} options={CURVES} onChange={(value) => setFilter("curva", value)} />
        {can.sales && (
          <>
            <Period key={`vendas-${formKey}`} label="Vendas no período" from={filters.vendas_de} to={filters.vendas_ate} onChange={(end, value) => setFilter(`vendas_${end}`, value)} />
            <FilterSelect
              label="Vendidos ou não"
              all="Com venda"
              value={filters.vendas}
              options={UNSOLD}
              disabled={!soldShown}
              onChange={(value) => setFilter("vendas", value)}
            />
          </>
        )}
        <Period key={`cadastro-${formKey}`} label="Cadastro" from={filters.cadastro_de} to={filters.cadastro_ate} onChange={(end, value) => setFilter(`cadastro_${end}`, value)} />
        <Period key={`atualizacao-${formKey}`} label="Atualização" from={filters.atualizacao_de} to={filters.atualizacao_ate} onChange={(end, value) => setFilter(`atualizacao_${end}`, value)} />
        <label className={styles.filter}>
          Ordenar por
          <select value={sortShown} onChange={(event) => changeSort(event.currentTarget.value, sort.desc)}>
            {sortColumns.map((column) => (
              <option key={column.id} value={column.sort}>
                {column.label}
              </option>
            ))}
          </select>
        </label>
        <label className={styles.filter}>
          Ordem
          <select value={sort.desc ? "1" : ""} onChange={(event) => changeSort(sortShown, event.currentTarget.value === "1")}>
            <option value="">Crescente</option>
            <option value="1">Decrescente</option>
          </select>
        </label>
        <label className={styles.filter}>
          Linhas na grade
          <select
            value={prefs.rows}
            onChange={(event) => {
              goToPage(0);
              savePrefs({ ...prefs, rows: Number(event.currentTarget.value) });
            }}
          >
            {PAGE_SIZES.map((size) => (
              <option key={size} value={size}>
                {size === 0 ? "Todas" : size}
              </option>
            ))}
          </select>
        </label>
        <button type="button" onClick={clearFilters} disabled={!filtered}>
          Limpar filtros
        </button>
        {wrongPeriod && <p className={`${styles.note} ${styles.noteError}`}>No período de {wrongPeriod}, a data inicial é depois da final.</p>}
      </div>

      <div className={styles.actions}>
        <button type="button" onClick={() => step("undo")} disabled={edits.undo.length === 0 || saving} title="Ctrl+Z">
          Desfazer
        </button>
        <button type="button" onClick={() => step("redo")} disabled={edits.redo.length === 0 || saving} title="Ctrl+Y">
          Refazer
        </button>
        <details className={styles.columns}>
          <summary>Colunas</summary>
          <div className={styles.columnsPanel}>
            {COLUMNS.filter((column) => column.id !== "name" && (column.id !== "stock" || can.stock) && (column.id !== "sold" || can.sales)).map((column) => (
              <label key={column.id} className={styles.toggle}>
                <input
                  type="checkbox"
                  checked={!prefs.hidden.includes(column.id)}
                  onChange={(event) =>
                    savePrefs({
                      ...prefs,
                      hidden: event.currentTarget.checked ? prefs.hidden.filter((id) => id !== column.id) : [...prefs.hidden, column.id],
                    })
                  }
                />
                {column.label}
              </label>
            ))}
            <button type="button" onClick={() => store(null)}>
              Voltar ao padrão
            </button>
          </div>
        </details>
        <label className={styles.toggle}>
          <input type="checkbox" checked={only !== null} disabled={!pending && only === null} onChange={(event) => showChanged(event.currentTarget.checked)} />
          Só os alterados
        </label>
        <span className={styles.spacer} />
        <button type="button" onClick={discardAll} disabled={!pending || saving}>
          Descartar
        </button>
        <button type="button" className={styles.primary} onClick={openSave} disabled={!pending || saving} title="Ctrl+S">
          {saving ? "Salvando..." : pending ? `Salvar (${number(changed.length)})` : "Salvar"}
        </button>
      </div>

      <div className={styles.formula}>
        <span className={styles.box}>{curColumn && rowCount > 0 ? `${curColumn.label} · ${number(base + cur.r + 1)}` : "-"}</span>
        <span className={styles.fx} aria-hidden="true">
          fx
        </span>
        <input
          ref={barInput}
          type="text"
          aria-label="Conteúdo da célula"
          readOnly={curLock !== null || !curRow || saving}
          onFocus={() => {
            if (!editing && curRow && curLock === null) edit(cur, { bar: true });
          }}
          onKeyDown={onEditorKey}
          onChange={(event) => typing(event.currentTarget.value)}
          onBlur={() => {
            if (!closing.current && editing?.bar) closeEditing(true);
          }}
          {...(editing ? editorProps(editing) : { value: shownNow?.text ?? "" })}
        />
        {curRow && (
          <Link href={`/produtos/${curRow.id}`} target="_blank">
            Abrir cadastro
          </Link>
        )}
      </div>
      <p className={`${styles.note} ${curProblem ? styles.noteError : ""}`} aria-live="polite">
        {note}
      </p>

      {loadError && (
        <>
          <ErrorNotice error={loadError} />
          <div>
            <button
              type="button"
              onClick={() => {
                setLoadError(null);
                setAttempt((n) => n + 1);
              }}
            >
              Tentar de novo
            </button>
          </div>
        </>
      )}

      {failureList.length > 0 && (
        <div className={styles.errors} role="alert">
          <strong>
            Nada foi salvo. {failureList.length === 1 ? "Há 1 erro" : `Há ${number(failureList.length)} erros`}, e suas mudanças continuam na tela.
          </strong>
          <ul>
            {failureList.slice(0, 200).map((failure) => (
              <li key={errorKey(failure.product_id, failure.field)}>
                <button type="button" onClick={() => goTo(failure.product_id, failure.field)}>
                  {data.rows.get(failure.product_id)?.name ?? "Produto"}
                  {failure.field && ` · ${COLUMN_BY_FIELD.get(failure.field)?.label ?? ""}`}
                </button>{" "}
                {failureText(failure)}
              </li>
            ))}
          </ul>
          <div className={styles.actions}>
            {fresh.size > 0 && (
              <button type="button" onClick={takeFresh}>
                Atualizar os produtos que outra pessoa mudou
              </button>
            )}
            <button type="button" onClick={dropFailed}>
              Descartar as mudanças dos produtos com erro
            </button>
          </div>
        </div>
      )}

      <div className={styles.frame}>
        <div
          ref={scroller}
          className={styles.scroller}
          role="grid"
          tabIndex={0}
          aria-label="Planilha de produtos"
          aria-describedby="planilha-ajuda"
          aria-multiselectable="true"
          aria-rowcount={(only ? rowCount : data.total) + 1}
          aria-colcount={columns.length + 1}
          aria-busy={!current || busy}
          aria-activedescendant={curRow && cur.r >= first && cur.r < last ? "planilha-atual" : undefined}
          onKeyDown={onGridKey}
          onCopy={(event) => onCopy(event, false)}
          onCut={(event) => onCopy(event, true)}
          onPaste={(event) => void onPaste(event)}
        >
          <div role="row" aria-rowindex={1} className={styles.head} style={{ gridTemplateColumns: template, width: totalWidth }}>
            <div role="columnheader" aria-label="Linha" className={styles.corner} />
            {columns.map((column, c) => (
              <div
                key={column.id}
                role="columnheader"
                aria-colindex={c + 2}
                aria-sort={sort.id === column.sort && !only ? (sort.desc ? "descending" : "ascending") : undefined}
                className={`${styles.th} ${c === 0 ? styles.frozen : ""}`}
              >
                <button
                  type="button"
                  tabIndex={-1}
                  title={`Ordenar por ${column.label}`}
                  onClick={() => changeSort(column.sort, sort.id === column.sort && !sort.desc)}
                >
                  {column.label}
                  {sort.id === column.sort && !only && <span aria-hidden="true">{sort.desc ? " ▼" : " ▲"}</span>}
                </button>
                <span className={styles.resize} aria-hidden="true" onPointerDown={(event) => startResize(event, column)} />
              </div>
            ))}
          </div>
          <div
            role="rowgroup"
            className={styles.canvas}
            style={{ height: Math.max(rowCount, 1) * ROW, width: totalWidth }}
            onMouseDown={onMouseDown}
            onMouseOver={onMouseOver}
            onDoubleClick={(event) => {
              // Coluna só de consulta: o duplo clique abre o cadastro completo.
              const hit = cellFrom(event.target);
              const row = hit && rowAt(hit.cell.r);
              if (hit && row && !columns[hit.cell.c].field) window.open(`/produtos/${row.id}`, "_blank", "noopener");
            }}
          >
            <div role="presentation" className={styles.rows} style={{ top: first * ROW }}>
              {lines}
            </div>
            {editing && options && options.length > 0 && (
              <div
                id="planilha-opcoes"
                role="listbox"
                aria-label={editing.column.label}
                className={styles.options}
                style={{
                  left: lefts[cur.c],
                  width: Math.max(curColumn.width, 220),
                  ...(optionsAbove ? { bottom: Math.max(rowCount, 1) * ROW - cur.r * ROW + 2 } : { top: (cur.r + 1) * ROW + 2 }),
                }}
                onMouseDown={(event) => event.preventDefault()}
              >
                {options.map((label, i) => (
                  <div
                    key={label}
                    id={`planilha-opcao-${i}`}
                    role="option"
                    aria-selected={i === editing.picked}
                    title={label}
                    className={styles.option}
                    ref={i === editing.picked ? (element) => element?.scrollIntoView({ block: "nearest" }) : undefined}
                    onClick={() => finishEditing(true, label)}
                  >
                    {label}
                  </div>
                ))}
              </div>
            )}
            {rowCount === 0 && <p className={styles.empty}>{current || only ? "Nenhum produto encontrado com estes filtros." : loadError ? "" : "Carregando os produtos..."}</p>}
          </div>
        </div>
        {offer && !editing && (
          <div className={styles.offer} role="group" aria-label="Repetir o valor nas outras linhas">
            <span aria-live="polite">
              Usar <strong>{offer.text}</strong> em {offer.column.label} nas outras linhas da grade?
            </span>
            {empties !== 0 && (
              <button type="button" disabled={busy || saving} onClick={() => void fillAll(offer, true)}>
                {empties === null ? "Só as vazias" : `Só as vazias (${number(empties)})`}
              </button>
            )}
            <button type="button" disabled={busy || saving} onClick={() => void fillAll(offer, false)}>
              Todas ({number(rowCount)})
            </button>
            <button
              type="button"
              aria-label="Fechar a sugestão"
              onClick={() => {
                setOffer(null);
                focusGrid();
              }}
            >
              ✕
            </button>
          </div>
        )}
      </div>

      <div className={styles.footer}>
        <span>
          {[
            only ? `${number(rowCount)} produto(s) alterado(s)` : `${number(data.total)} produto(s)`,
            range.r2 > range.r1 && `${number(range.r2 - range.r1 + 1)} linhas selecionadas`,
            pending ? `${number(edits.cells.size)} mudança(s) em ${number(changed.length)} produto(s), ainda não salva(s)` : "Nada a salvar",
            invalidCount > 0 && `${number(invalidCount)} célula(s) com erro`,
            !current && data.query !== null && !loadError && "Carregando...",
          ]
            .filter(Boolean)
            .join(" · ")}
        </span>
        {!only && prefs.rows > 0 && grid.pages > 1 && (
          <nav className={styles.pager} aria-label="Páginas da grade">
            <button type="button" disabled={grid.page === 0} onClick={() => goToPage(grid.page - 1)}>
              Anterior
            </button>
            <span>
              Linhas {number(base + 1)} a {number(base + rowCount)}, página {number(grid.page + 1)} de {number(grid.pages)}
            </span>
            <button type="button" disabled={grid.page + 1 >= grid.pages} onClick={() => goToPage(grid.page + 1)}>
              Próxima
            </button>
          </nav>
        )}
        <span role="status" className={message?.error ? styles.messageError : styles.message}>
          {message?.text}
        </span>
      </div>
      <p id="planilha-ajuda" className={styles.note}>
        Setas, Tab e Enter andam; F2 ou digitar edita; Shift com as setas ou o mouse seleciona; Ctrl+C e Ctrl+V trocam com o Excel; Ctrl+D repete para baixo; Delete
        limpa; Ctrl+S salva. Esc e depois Tab sai da planilha.
      </p>

      {summary && <SaveDialog summary={summary} saving={saving} error={saveError} onSave={save} onClose={() => setConfirming(false)} />}
    </div>
  );
}

function FilterSelect({
  label,
  value,
  options,
  onChange,
  all = "Todos",
  disabled = false,
}: {
  label: string;
  value: string;
  options: { value: string; label: string }[];
  onChange: (value: string) => void;
  all?: string;
  disabled?: boolean;
}) {
  return (
    <label className={styles.filter}>
      {label}
      <select value={value} disabled={disabled} onChange={(event) => onChange(event.currentTarget.value)}>
        <option value="">{all}</option>
        {options.map((option) => (
          <option key={option.value} value={option.value}>
            {option.label}
          </option>
        ))}
      </select>
    </label>
  );
}

/** Duas datas com um nome só. */
function Period({ label, from, to, onChange }: { label: string; from: string; to: string; onChange: (end: "de" | "ate", value: string) => void }) {
  return (
    <fieldset className={styles.period}>
      <legend>{label}</legend>
      {(["de", "ate"] as const).map((end) => (
        <input
          key={end}
          type="date"
          min="1900-01-01"
          max="9999-12-31"
          aria-label={`${label}, ${end === "de" ? "de" : "até"}`}
          defaultValue={end === "de" ? from : to}
          onChange={(event) => {
            // Digitando o ano, o campo passa por 0002, 0020...: espera ele ficar inteiro.
            const { value } = event.currentTarget;
            if ((value === "" || value >= "1900") && value !== (end === "de" ? from : to)) onChange(end, value);
          }}
        />
      ))}
    </fieldset>
  );
}

/** Conferência antes de gravar: quantos produtos, o que muda e o preço e o status do antigo para o novo. */
function SaveDialog({
  summary,
  saving,
  error,
  onSave,
  onClose,
}: {
  summary: ReturnType<typeof summarize>;
  saving: boolean;
  error?: ApiError;
  onSave: (reason: string) => void;
  onClose: () => void;
}) {
  const dialog = useRef<HTMLDialogElement>(null);
  useEffect(() => {
    dialog.current?.showModal();
    // O foco começa no motivo; sem ele, no Salvar (e não na lista de preços).
    dialog.current?.querySelector<HTMLElement>("input, button[type=submit]")?.focus();
  }, []);
  const { products, columns, prices, statuses } = summary;
  return (
    <dialog
      ref={dialog}
      className={styles.dialog}
      aria-labelledby="salvar-planilha"
      onCancel={(event) => {
        if (saving) event.preventDefault();
      }}
      onClose={onClose}
    >
      <form
        className={styles.dialogBody}
        onSubmit={(event) => {
          event.preventDefault();
          onSave(String(new FormData(event.currentTarget).get("reason") ?? "").trim());
        }}
      >
        <h2 id="salvar-planilha">Salvar mudanças em {products === 1 ? "1 produto" : `${number(products)} produtos`}</h2>
        <p>{columns.map(({ label, count }) => `${label} (${number(count)})`).join(", ")}. Se houver algum erro, nada é salvo.</p>
        {[
          { title: "Preço de venda (todas as filiais)", moves: prices },
          { title: "Status da rede", moves: statuses },
        ].map(
          ({ title, moves }) =>
            moves.length > 0 && (
              <div key={title} className={styles.moves} tabIndex={0} role="region" aria-label={title}>
                <table>
                  <thead>
                    <tr>
                      <th>Produto</th>
                      <th>{title} hoje</th>
                      <th>Novo</th>
                    </tr>
                  </thead>
                  <tbody>
                    {moves.map((move) => (
                      <tr key={move.id}>
                        <td>{move.name}</td>
                        <td>{move.from}</td>
                        <td>
                          <strong>{move.to}</strong>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            ),
        )}
        {(prices.length > 0 || statuses.length > 0) && (
          <label>
            {statuses.length > 0 ? "Motivo (obrigatório para mudar o status)" : "Motivo (opcional)"}
            <ReasonInput place="product.sheet" required={statuses.length > 0} />
          </label>
        )}
        <ErrorNotice error={error} />
        <div className={styles.dialogActions}>
          <button type="button" disabled={saving} onClick={() => dialog.current?.close()}>
            Voltar
          </button>
          <button type="submit" disabled={saving}>
            {saving ? "Salvando..." : "Salvar"}
          </button>
        </div>
      </form>
    </dialog>
  );
}
