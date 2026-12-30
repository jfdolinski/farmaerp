"use client";

import { useEffect, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { saveTemplate } from "./actions";
import { ColorField } from "./color-field";
import {
  alignElements,
  clamp,
  commit,
  distributeElements,
  fitElement,
  freeGroup,
  freshCopies,
  HANDLES,
  matchRatio,
  moveElements,
  redo,
  reorderElements,
  resizeElement,
  setGroup,
  startHistory,
  turnElement,
  undo,
  withGroups,
  type Align,
  type Handle,
} from "./editor-logic";
import look from "./etiquetas.module.css";
import {
  FIELDS,
  labelPositions,
  LINE_HEIGHT,
  PRESETS,
  qrProblem,
  qrText,
  SAMPLE_DATA,
  sheetProblem,
  type ElementType,
  type LabelElement,
  type LabelImage,
  type LabelShape,
  type LabelSheet,
  type LabelTemplate,
} from "./label";
import { LabelView, qrDrawing, QR_QUIET } from "./label-view";
import { Layers } from "./layers";
import { ProductPreview } from "./product-preview";
import { sealElements, SEALS, type Seal } from "./seals";
import { SHAPES, TYPE_NAMES } from "./names";

/** Pixels de tela por milímetro em zoom 100% (96 px por polegada, como o navegador imprime). */
const PX_PER_MM = 96 / 25.4;
const SHEET_FIELDS: [keyof LabelSheet, string, number][] = [
  ["page_width", "Largura da folha (mm)", 0.1],
  ["page_height", "Altura da folha (mm)", 0.1],
  ["margin_left", "Margem esquerda (mm)", 0.1],
  ["margin_top", "Margem de cima (mm)", 0.1],
  ["columns", "Colunas por folha", 1],
  ["rows", "Linhas por folha", 1],
  ["label_width", "Largura da etiqueta (mm)", 0.1],
  ["label_height", "Altura da etiqueta (mm)", 0.1],
  ["gap_x", "Espaço entre colunas (mm)", 0.1],
  ["gap_y", "Espaço entre linhas (mm)", 0.1],
];
const SHOW_WHEN: [NonNullable<LabelElement["showWhen"]>, string][] = [
  ["discount", "Só com desconto"],
  ["no_discount", "Só sem desconto"],
  ["quantity", "Só quando é preciso levar mais de um"],
  ["take_pay", "Só no leve e pague"],
];

/** Lista de campos para pôr no meio de um texto: cada um entra no fim, entre chaves. */
function InsertField({ onInsert }: { onInsert: (token: string) => void }) {
  return (
    <label className={look.wide}>
      Pôr um campo no texto
      <select value="" onChange={(event) => event.target.value && onInsert(`{${event.target.value}}`)}>
        <option value="">Escolha o campo…</option>
        {Object.values(FIELDS).map((field) => (
          <option key={field.token} value={field.token}>{field.label} · {`{${field.token}}`}</option>
        ))}
      </select>
    </label>
  );
}
const ALIGNS: [Align, string, string][] = [
  ["left", "⇤", "Alinhar à esquerda"],
  ["center", "↔", "Centralizar na largura"],
  ["right", "⇥", "Alinhar à direita"],
  ["top", "⤒", "Alinhar em cima"],
  ["middle", "↕", "Centralizar na altura"],
  ["bottom", "⤓", "Alinhar embaixo"],
];
/** O mesmo limite do banco. */
const MAX_ELEMENTS = 80;
/** Espaço da régua, em pixels. */
const RULER = 20;
const localError = (message: string, action: string, code = "FA355"): ApiError => ({ code, message, action, retryable: false, traceId: null });

/** Elementos copiados. Fica fora da tela para colar também em outro modelo. */
let clipboard: LabelElement[] = [];
const setClipboard = (list: LabelElement[]) => {
  clipboard = list;
};

/** O que se desfaz e refaz: a folha e os elementos. */
interface Doc {
  sheet: LabelSheet;
  elements: LabelElement[];
}

/** Régua em milímetros: um traço por milímetro (ou a cada 5, quando não cabe) e o número a cada 10. */
function Ruler({ length, scale, vertical }: { length: number; scale: number; vertical?: boolean }) {
  const step = scale >= 4 ? 1 : 5;
  const marks = Array.from({ length: Math.floor(length / step) + 1 }, (_, index) => index * step);
  const size = length * scale + 1;
  const numbers = scale * 10 >= 24 ? 10 : 50;
  return (
    <svg className={look.ruler} width={vertical ? RULER : size} height={vertical ? size : RULER} aria-hidden="true">
      {marks.map((mark) => {
        const tick = mark % 10 === 0 ? 9 : mark % 5 === 0 ? 6 : 3;
        const at = mark * scale + 0.5;
        return vertical ? (
          <g key={mark}>
            <line x1={RULER - tick} x2={RULER} y1={at} y2={at} />
            {mark % numbers === 0 && mark > 0 && <text x={RULER - 10} y={at + 3} textAnchor="end">{mark}</text>}
          </g>
        ) : (
          <g key={mark}>
            <line x1={at} x2={at} y1={RULER - tick} y2={RULER} />
            {mark % numbers === 0 && mark > 0 && <text x={at} y={9} textAnchor="middle">{mark}</text>}
          </g>
        );
      })}
    </svg>
  );
}

/** Quadrinho com menos de 0,35 mm: a câmera do celular começa a falhar. */
function smallQr(element: LabelElement): boolean {
  const drawing = qrDrawing(qrText(element, SAMPLE_DATA));
  return drawing !== null && Math.min(element.w, element.h) / (drawing.size + 2 * QR_QUIET) < 0.35;
}

/** Reduz a imagem no navegador (lado maior até 1000 px) e mantém a transparência em PNG quando cabe em 1 MB. */
async function prepare(file: File): Promise<Blob> {
  const bitmap = await createImageBitmap(file);
  const scale = Math.min(1, 1000 / Math.max(bitmap.width, bitmap.height));
  const canvas = document.createElement("canvas");
  canvas.width = Math.max(1, Math.round(bitmap.width * scale));
  canvas.height = Math.max(1, Math.round(bitmap.height * scale));
  canvas.getContext("2d")?.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
  bitmap.close();
  const attempts: [string, number | undefined][] = [["image/png", undefined], ["image/jpeg", 0.9], ["image/jpeg", 0.75]];
  for (const [type, quality] of attempts) {
    const blob = await new Promise<Blob | null>((resolve) => canvas.toBlob(resolve, type, quality));
    if (blob && blob.size <= 1024 * 1024) return blob;
  }
  throw new Error("grande");
}

export const emptyTemplate = (): LabelTemplate => ({
  id: "",
  name: "",
  ...PRESETS[0].sheet,
  elements: [
    { type: "field", field: "product.name", x: 2, y: 2, w: 59.5, h: 8, fontSize: 8, font: "sans", align: "left", bold: true, italic: false, prefix: "", suffix: "", smallCents: false },
    { type: "field", field: "product.price", x: 30, y: 11, w: 31.5, h: 12, fontSize: 22, font: "sans", align: "right", bold: true, italic: false, prefix: "R$ ", suffix: "", smallCents: true },
    { type: "barcode", x: 2, y: 11, w: 27, h: 12 },
  ],
  is_active: true,
  updated_at: "",
});

interface Drag {
  mode: "move" | Handle;
  /** Junta o arrasto inteiro num passo só do desfazer. */
  tag: string;
  startX: number;
  startY: number;
  moved: boolean;
  selected: number[];
  origin: LabelElement[];
}

/** Editor de um modelo: a folha, a etiqueta em tamanho ampliado e as propriedades do elemento marcado. */
export function TemplateEditor({
  template,
  images: initialImages,
  branches,
  onClose,
}: {
  template: LabelTemplate;
  images: LabelImage[];
  branches: { id: string; name: string }[];
  onClose: (saved: boolean) => void;
}) {
  const [name, setName] = useState(template.name);
  const [active, setActive] = useState(template.is_active);
  const [history, setHistory] = useState(() => {
    const { page_width, page_height, margin_top, margin_left, columns, rows, label_width, label_height, gap_x, gap_y } = template;
    const first: Doc = {
      sheet: { page_width, page_height, margin_top, margin_left, columns, rows, label_width, label_height, gap_x, gap_y },
      elements: template.elements,
    };
    return startHistory(first);
  });
  const { sheet, elements } = history.now;
  const [selection, setSelection] = useState<number[]>([]);
  const [canPaste, setCanPaste] = useState(clipboard.length > 0);
  const [magnet, setMagnet] = useState(true);
  const [grid, setGrid] = useState(false);
  /** Quantas vezes a mais que o tamanho que cabe na área de edição. */
  const [magnify, setMagnify] = useState(1);
  const [guides, setGuides] = useState<{ x: number[]; y: number[] }>({ x: [], y: [] });
  const [images, setImages] = useState(initialImages);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const [uploading, setUploading] = useState(false);
  const drag = useRef<Drag | null>(null);
  const drags = useRef(0);
  /** O foco que vem do clique não muda a seleção: quem decide é o clique. */
  const pressing = useRef(false);
  const file = useRef<HTMLInputElement>(null);

  // A etiqueta ampliada para caber na área de edição, sem passar de 8 vezes.
  const zoom = clamp(Math.min(640 / (sheet.label_width * PX_PER_MM), 420 / (sheet.label_height * PX_PER_MM)), 0.5, 8) * magnify;
  const px = (value: number) => value * PX_PER_MM * zoom;
  // Desfazer pode tirar um elemento que estava marcado.
  const marked = selection.filter((index) => index < elements.length);
  const selected = marked.length === 1 ? marked[0] : null;
  const current = selected === null ? null : elements[selected];
  const problem = sheetProblem(sheet);
  const stuck = marked.some((index) => elements[index].locked);
  const grouped = marked.some((index) => elements[index].group !== undefined);

  /** Toda alteração passa por aqui, para dar para desfazer. A mesma tag seguida é um passo só. */
  const update = (next: (doc: Doc) => Doc, tag: string | null = null) => setHistory((before) => commit(before, next(before.now), tag));
  const setElements = (next: (list: LabelElement[]) => LabelElement[], tag: string | null = null) =>
    update((doc) => {
      const list = next(doc.elements);
      return list === doc.elements ? doc : { ...doc, elements: list };
    }, tag);
  const change = (index: number, patch: Partial<LabelElement>, tag: string | null = `${index}:${Object.keys(patch).join()}`) =>
    setElements(
      (list) => list.map((element, at) => (at === index ? { ...element, ...patch } : element)),
      tag,
    );
  /** Marcar outra coisa encerra o passo: o que vier depois se desfaz separado. */
  const select = (next: number[]) => {
    setSelection(next);
    setHistory((before) => (before.tag === null ? before : { ...before, tag: null }));
  };

  const label = { width: sheet.label_width, height: sheet.label_height };
  const fit = (element: LabelElement) => fitElement(element, label);

  /** Preço montado: "R$" pequeno, reais grandes e centavos no alto. */
  function addPrice() {
    add("field", {
      field: "product.price", prefix: "R$ ", smallPrefix: true, smallCents: true, shrink: true, bold: true, fontSize: 28,
      align: "center", valign: "middle", h: Math.min(12, sheet.label_height - 1),
    });
  }

  function add(type: ElementType, extra: Partial<LabelElement> = {}) {
    const base = { x: 1, y: 1, w: Math.min(30, sheet.label_width - 1), h: Math.min(6, sheet.label_height - 1) };
    const qrSide = Math.min(20, sheet.label_width - 1, sheet.label_height - 1);
    const byType: Record<ElementType, Partial<LabelElement>> = {
      text: { text: "Texto", fontSize: 10, font: "sans", align: "left", bold: false, italic: false },
      field: { field: "product.name", prefix: "", suffix: "", fontSize: 10, font: "sans", align: "left", bold: false, italic: false, smallCents: false },
      image: { w: Math.min(15, sheet.label_width - 1), h: Math.min(15, sheet.label_height - 1) },
      barcode: { h: Math.min(12, sheet.label_height - 1) },
      line: { h: 0.5, stroke: 0.3 },
      rect: { w: Math.min(20, sheet.label_width - 1), h: Math.min(10, sheet.label_height - 1), stroke: 0.3 },
      qr: { qrKind: "whatsapp", text: "", w: qrSide, h: qrSide },
      shape: { shape: "ellipse", w: qrSide, h: qrSide, stroke: 0.3 },
    };
    insert([fit({ type, ...base, ...byType[type], ...extra })]);
  }

  /** Inclui e deixa marcados os novos. */
  function insert(added: LabelElement[]): boolean {
    if (added.length === 0) return false;
    if (elements.length + added.length > MAX_ELEMENTS) {
      setError(localError(`A etiqueta aceita até ${MAX_ELEMENTS} elementos.`, "Tire algum elemento para incluir outro.", "FA352"));
      return false;
    }
    setError(undefined);
    setElements((list) => [...list, ...added]);
    setSelection(added.map((_, index) => elements.length + index));
    return true;
  }

  const addSeal = (seal: Seal) => insert(sealElements(seal, label, freeGroup(elements)).map(fit));

  /** Acerta a caixa pela proporção da imagem, para não sobrar espaço nem cortar. */
  function fitToImage(index: number) {
    const element = elements[index];
    const picture = new window.Image();
    picture.onload = () => {
      if (picture.naturalWidth === 0 || picture.naturalHeight === 0) return;
      // Se a imagem demorou, só mexe se o elemento ainda for o mesmo.
      setElements((list) => (list[index] === element ? list.map((item, at) => (at === index ? matchRatio(item, picture.naturalWidth / picture.naturalHeight, label) : item)) : list));
    };
    picture.onerror = () => setError(localError("Não foi possível abrir esta imagem.", "Tente de novo ou escolha outra imagem."));
    picture.src = `/etiquetas/imagem/${element.imageId}`;
  }

  function remove() {
    if (marked.length === 0 || stuck) return;
    setElements((list) => list.filter((_, at) => !marked.includes(at)));
    setSelection([]);
  }

  // Na ordem da etiqueta, para o que estava por cima continuar por cima.
  const chosen = () => elements.filter((_, index) => marked.includes(index));
  /** A cópia sai 2 mm para o lado e para baixo, para não esconder o original. */
  const shifted = (list: LabelElement[]) =>
    freshCopies(moveElements(list, list.map((_, index) => index), { x: 2, y: 2 }, label, { distance: 0, step: 0.01 }).elements.map(fit), elements);

  function copy() {
    if (marked.length === 0) return;
    setClipboard(chosen());
    setCanPaste(true);
  }

  function paste() {
    if (clipboard.length === 0) return;
    const list = shifted(clipboard);
    if (insert(list)) setClipboard(list);
  }

  const duplicate = () => insert(shifted(chosen()));
  const align = (how: Align) => setElements((list) => alignElements(list, marked, how, label));
  const distribute = (axis: "x" | "y") => setElements((list) => distributeElements(list, marked, axis));

  /** Muda a ordem: o que vem depois fica por cima. */
  function reorder(indexes: number[], step: 1 | -1) {
    const result = reorderElements(elements, indexes, step);
    setElements(() => result.elements);
    setSelection(result.selected);
  }

  function toggleGroup() {
    setElements((list) => setGroup(list, marked, grouped ? undefined : freeGroup(list)));
  }

  /** Travar vale para o grupo inteiro: senão o grupo se desmancharia ao mover. */
  const lock = (index: number, locked: boolean) =>
    setElements((list) => {
      const members = withGroups(list, [index]);
      return list.map((element, at) => (members.includes(at) ? { ...element, locked: locked || undefined } : element));
    });

  function pointerDown(event: React.PointerEvent, index: number, mode: Drag["mode"]) {
    event.stopPropagation();
    pressing.current = true;
    if (event.shiftKey || event.ctrlKey || event.metaKey) {
      const members = withGroups(elements, [index]);
      select(marked.includes(index) ? marked.filter((at) => !members.includes(at)) : [...new Set([...marked, ...members])]);
      return;
    }
    event.currentTarget.setPointerCapture(event.pointerId);
    const moving = marked.includes(index) && !stuck ? marked : withGroups(elements, [index]);
    if (moving !== marked) select(moving);
    drags.current += 1;
    drag.current = {
      mode, tag: `drag:${drags.current}`, startX: event.clientX, startY: event.clientY, moved: false, selected: moving, origin: elements,
    };
  }

  function pointerMove(event: React.PointerEvent) {
    const state = drag.current;
    if (!state) return;
    const dx = event.clientX - state.startX;
    const dy = event.clientY - state.startY;
    // Um tremor da mão no clique não tira o elemento do lugar.
    if (!state.moved && Math.hypot(dx, dy) < 3) return;
    state.moved = true;
    const scale = PX_PER_MM * zoom;
    const options = { distance: magnet && !event.altKey ? 6 / scale : 0, step: grid ? 1 : 0.5 };
    let delta = { x: dx / scale, y: dy / scale };
    let result;
    if (state.mode === "move") {
      result = moveElements(state.origin, state.selected, delta, label, options);
    } else {
      // No elemento inclinado, o arrasto é medido na direção dos lados dele.
      const angle = ((state.origin[state.selected[0]].tilt ?? 0) * Math.PI) / 180;
      delta = { x: delta.x * Math.cos(angle) + delta.y * Math.sin(angle), y: delta.y * Math.cos(angle) - delta.x * Math.sin(angle) };
      result = resizeElement(state.origin, state.selected[0], state.mode, delta, label, options);
    }
    const next = result.elements;
    setElements(() => next, state.tag);
    setGuides(result.guides);
  }

  function pointerEnd() {
    drag.current = null;
    pressing.current = false;
    setGuides({ x: [], y: [] });
  }

  // Teclado. Dentro de um campo as teclas são dele, menos desfazer e refazer nos painéis do elemento e da folha:
  // o valor deles vem do histórico, e o desfazer do navegador não funciona ali.
  useEffect(() => {
    function key(event: KeyboardEvent) {
      pressing.current = false;
      const target = event.target as HTMLElement | null;
      const elsewhere = target instanceof HTMLInputElement && target.type !== "checkbox" && (!target.closest("fieldset") || target.closest("[data-own-keys]") !== null);
      const command = event.ctrlKey || event.metaKey;
      const letter = event.key.toLowerCase();
      if (elsewhere || event.altKey || pending) return;
      const run = (action: () => void) => {
        event.preventDefault();
        action();
      };
      if (command && letter === "z") return run(() => setHistory(event.shiftKey ? redo : undo));
      if (command && letter === "y") return run(() => setHistory(redo));
      if (target && /^(INPUT|SELECT)$/.test(target.tagName)) return;
      if (command) {
        if (letter === "a") return run(() => select(elements.flatMap((element, index) => (element.locked || element.hidden ? [] : [index]))));
        if (letter === "v" && clipboard.length > 0) return run(paste);
        if (marked.length === 0) return;
        // Texto marcado na página: copiar é dele.
        if (letter === "c" && !window.getSelection()?.toString()) return run(copy);
        if (letter === "d") return run(duplicate);
        if (letter === "g" && (grouped || marked.length > 1) && !stuck) return run(toggleGroup);
        return;
      }
      if (marked.length === 0) return;
      const step = event.shiftKey ? 5 : 0.5;
      const moves: Record<string, [number, number]> = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] };
      if (event.key === "Escape") run(() => select([]));
      else if (stuck) return;
      else if (event.key === "Delete") run(remove);
      else if (moves[event.key]) {
        const [x, y] = moves[event.key];
        // Passo miúdo só para não arredondar a posição de quem já estava fora da grade.
        run(() => setElements((list) => moveElements(list, marked, { x, y }, label, { distance: 0, step: 0.01 }).elements, `keys:${marked.join()}`));
      }
    }
    window.addEventListener("keydown", key);
    return () => window.removeEventListener("keydown", key);
  });

  async function upload(chosen: File | undefined) {
    setError(undefined);
    if (!chosen) return;
    if (!["image/jpeg", "image/png", "image/webp"].includes(chosen.type)) {
      setError(localError("Este arquivo não é uma imagem aceita.", "Escolha uma imagem JPEG, PNG ou WebP."));
      return;
    }
    setUploading(true);
    try {
      const blob = await prepare(chosen);
      const response = await fetch(`/etiquetas/imagem?name=${encodeURIComponent(chosen.name.replace(/\.[a-z0-9]+$/i, "").slice(0, 80))}`, {
        method: "PUT",
        headers: { "Content-Type": blob.type },
        body: blob,
      });
      if (!response.ok) {
        setError((await response.json()) as ApiError);
        return;
      }
      const image = (await response.json()) as LabelImage;
      setImages((list) => (list.some((item) => item.id === image.id) ? list : [...list, image]));
      add("image", { imageId: image.id });
    } catch {
      setError(localError("Não foi possível preparar esta imagem.", "Escolha outra imagem, de preferência em PNG ou JPEG."));
    } finally {
      setUploading(false);
      if (file.current) file.current.value = "";
    }
  }

  function save() {
    const wrong = elements.findIndex((element) => qrProblem(element) !== null);
    if (wrong >= 0) {
      select([wrong]);
      setError(localError(qrProblem(elements[wrong]) ?? "", "Corrija o QR Code marcado e grave de novo.", "FA352"));
      return;
    }
    setError(undefined);
    startTransition(async () => {
      const result = await saveTemplate({ id: template.id || null, name, ...sheet, elements: elements.map(fit), is_active: active });
      if (result.error) setError(result.error);
      else onClose(true);
    });
  }

  function setSheetField(field: keyof LabelSheet, value: string) {
    const number = Number(value.replace(",", "."));
    if (!Number.isFinite(number) || number < 0) return;
    update(
      (doc) => ({ ...doc, sheet: { ...doc.sheet, [field]: field === "columns" || field === "rows" ? Math.max(1, Math.round(number)) : number } }),
      `sheet:${field}`,
    );
  }

  const number = (value: number | undefined, fallback: number) => String(value ?? fallback);
  const sheetScale = Math.min(260 / sheet.page_width, 200 / sheet.page_height);

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Nome do modelo{" "}
          <input value={name} maxLength={60} onChange={(event) => setName(event.target.value)} placeholder="Ex.: Gôndola 63 × 25" />
        </label>
        <label className={styles.check}>
          <input type="checkbox" checked={active} onChange={(event) => setActive(event.target.checked)} /> Ativo
        </label>
        <button type="button" disabled={pending || name.trim() === "" || problem !== null} onClick={save}>
          {pending ? "Gravando…" : "Gravar modelo"}
        </button>
        <button type="button" className="secondary" disabled={pending} onClick={() => onClose(false)}>
          Voltar sem gravar
        </button>
      </div>
      <ErrorNotice error={error} />

      <div className={look.editor}>
        <div>
          <div className={look.toolbar}>
            <button type="button" onClick={() => add("text")}>+ Texto</button>
            <button type="button" onClick={() => add("field")}>+ Campo</button>
            <button type="button" onClick={addPrice}>+ Preço montado</button>
            <button type="button" onClick={() => add("barcode")}>+ Código de barras</button>
            <button type="button" onClick={() => add("qr")}>+ QR Code</button>
            <button type="button" disabled={uploading} onClick={() => file.current?.click()}>
              {uploading ? "Enviando…" : "+ Imagem"}
            </button>
            <button type="button" onClick={() => add("line")}>+ Linha</button>
            <button type="button" onClick={() => add("rect")}>+ Retângulo</button>
            <select aria-label="Incluir uma forma" className={look.menu} value="" onChange={(event) => event.target.value && add("shape", { shape: event.target.value as LabelShape })}>
              <option value="">+ Forma…</option>
              {SHAPES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
            </select>
            <select aria-label="Incluir um selo pronto" className={look.menu} value="" onChange={(event) => { const seal = SEALS[Number(event.target.value)]; if (event.target.value && seal) addSeal(seal); }}>
              <option value="">+ Selo pronto…</option>
              {SEALS.map((seal, index) => <option key={seal.name} value={index}>{seal.name}: {seal.about}</option>)}
            </select>
            <input
              ref={file}
              type="file"
              accept="image/jpeg,image/png,image/webp"
              hidden
              aria-label="Imagem para a etiqueta"
              onChange={(event) => void upload(event.target.files?.[0])}
            />
          </div>
          <div className={look.toolbar} role="toolbar" aria-label="Edição">
            <button type="button" className="secondary" title="Ctrl+Z" disabled={history.past.length === 0} onClick={() => setHistory(undo)}>↶ Desfazer</button>
            <button type="button" className="secondary" title="Ctrl+Y" disabled={history.future.length === 0} onClick={() => setHistory(redo)}>↷ Refazer</button>
            <button type="button" className="secondary" title="Ctrl+C" disabled={marked.length === 0} onClick={copy}>Copiar</button>
            <button type="button" className="secondary" title="Ctrl+V" disabled={!canPaste} onClick={paste}>Colar</button>
            <button type="button" className="secondary" title="Ctrl+D" disabled={marked.length === 0} onClick={duplicate}>Duplicar</button>
            <button type="button" className="secondary" title="Ctrl+G. O grupo é marcado e movido junto; dois cliques marcam um só." disabled={stuck || (!grouped && marked.length < 2)} onClick={toggleGroup}>
              {grouped ? "Desagrupar" : "Agrupar"}
            </button>
            <label className={styles.check} title="Ao arrastar, o elemento gruda nas bordas e no meio da etiqueta e dos outros elementos. Com Alt apertado, não gruda.">
              <input type="checkbox" checked={magnet} onChange={(event) => setMagnet(event.target.checked)} /> Ímã
            </label>
            <label className={styles.check} title="Quadros de 5 mm; ao arrastar, anda de 1 em 1 mm">
              <input type="checkbox" checked={grid} onChange={(event) => setGrid(event.target.checked)} /> Grade
            </label>
            <span className={look.zoom} role="group" aria-label="Zoom">
              <button type="button" className={`secondary ${look.icon}`} aria-label="Diminuir o zoom" disabled={magnify <= 0.5} onClick={() => setMagnify((before) => clamp(before / 1.25, 0.5, 5))}>−</button>
              <button type="button" className="secondary" title="Voltar ao tamanho que cabe na tela" onClick={() => setMagnify(1)}>{Math.round(magnify * 100)}%</button>
              <button type="button" className={`secondary ${look.icon}`} aria-label="Aumentar o zoom" disabled={magnify >= 5} onClick={() => setMagnify((before) => clamp(before * 1.25, 0.5, 5))}>+</button>
            </span>
          </div>
          <div className={look.canvasWrap} onPointerDown={() => select([])}>
            <div className={look.rulers} style={{ gridTemplateColumns: `${RULER}px ${px(sheet.label_width)}px` }}>
              <span />
              <Ruler length={sheet.label_width} scale={PX_PER_MM * zoom} />
              <Ruler length={sheet.label_height} scale={PX_PER_MM * zoom} vertical />
              <div
                className={look.canvas}
                style={{ width: px(sheet.label_width), height: px(sheet.label_height) }}
                onPointerMove={pointerMove}
                onPointerUp={pointerEnd}
                onPointerCancel={pointerEnd}
                aria-label="Etiqueta em edição"
              >
                <div className={look.scaled} style={{ transform: `scale(${zoom})` }}>
                  <LabelView width={sheet.label_width} height={sheet.label_height} elements={elements} data={SAMPLE_DATA} showAll={marked} />
                </div>
                {grid && <div className={look.grid} style={{ backgroundSize: `${px(5)}px ${px(5)}px` }} />}
                {elements.map((element, index) => !element.hidden && (
                  <div
                    key={index}
                    className={`${look.box} ${marked.includes(index) ? look.selected : ""} ${element.locked ? look.locked : ""}`}
                    style={{ left: px(element.x), top: px(element.y), width: px(element.w), height: px(element.h), transform: element.tilt ? `rotate(${element.tilt}deg)` : undefined }}
                    onPointerDown={(event) => pointerDown(event, index, "move")}
                    onDoubleClick={() => select([index])}
                    role="button"
                    tabIndex={0}
                    aria-label={`${TYPE_NAMES[element.type]} ${index + 1}`}
                    aria-pressed={marked.includes(index)}
                    onFocus={() => {
                      if (!pressing.current) select(withGroups(elements, [index]));
                    }}
                  >
                    {index === selected && !element.locked &&
                      HANDLES.filter((handle) => handle.length === 2 || px(handle === "n" || handle === "s" ? element.w : element.h) >= 36).map((handle) => (
                        <span key={handle} className={`${look.handle} ${look[handle]}`} onPointerDown={(event) => pointerDown(event, index, handle)} />
                      ))}
                  </div>
                ))}
                {guides.x.map((at) => <div key={`x${at}`} className={look.guideX} style={{ left: px(at) }} />)}
                {guides.y.map((at) => <div key={`y${at}`} className={look.guideY} style={{ top: px(at) }} />)}
              </div>
            </div>
          </div>
          <p className={styles.hint}>
            A etiqueta aparece ampliada {zoom.toLocaleString("pt-BR", { maximumFractionDigits: 1 })} vezes, com dados de exemplo; fica apagado o que não sairia com eles (por exemplo, o que é só para produto sem desconto). Arraste para mover e
            puxe um canto ou lado para mudar o tamanho. Com Shift apertado, o clique marca vários. As setas do teclado movem meio milímetro (com
            Shift, 5 mm) e Delete tira da etiqueta. Num grupo, dois cliques marcam um elemento só. O que está travado se escolhe em Camadas.
          </p>
        </div>

        <div className={styles.stack}>
          <fieldset className={styles.fieldset}>
            <legend>
              {current && selected !== null ? `${TYPE_NAMES[current.type]} ${selected + 1}` : marked.length > 1 ? `${marked.length} elementos marcados` : "Elemento"}
            </legend>
            {marked.length > 0 && (
              <div className={look.toolbar} role="toolbar" aria-label="Alinhar">
                {ALIGNS.map(([how, icon, name]) => (
                  <button key={how} type="button" className={`secondary ${look.icon}`} title={`${name} ${marked.length === 1 ? "da etiqueta" : "dos marcados"}`} aria-label={name} disabled={stuck} onClick={() => align(how)}>
                    {icon}
                  </button>
                ))}
                {marked.length > 1 && (
                  <>
                    <button type="button" className="secondary" disabled={stuck || marked.length < 3} title="Mesmo espaço entre eles, na largura (três ou mais)" onClick={() => distribute("x")}>Distribuir na largura</button>
                    <button type="button" className="secondary" disabled={stuck || marked.length < 3} title="Mesmo espaço entre eles, na altura (três ou mais)" onClick={() => distribute("y")}>Distribuir na altura</button>
                    <button type="button" className="secondary" disabled={reorderElements(elements, marked, 1).elements === elements} onClick={() => reorder(marked, 1)}>Trazer para a frente</button>
                    <button type="button" className="secondary" disabled={reorderElements(elements, marked, -1).elements === elements} onClick={() => reorder(marked, -1)}>Enviar para trás</button>
                    <button type="button" className="secondary" disabled={stuck} onClick={remove}>Tirar da etiqueta</button>
                  </>
                )}
              </div>
            )}
            {marked.length > 1 ? (
              <p className={styles.hint}>Arraste um deles para mover todos juntos. Para mudar letra e cor, marque um só (num grupo, com dois cliques).</p>
            ) : !current || selected === null ? (
              <p className={styles.hint}>Clique em um elemento da etiqueta para alterar, ou inclua um pelos botões acima.</p>
            ) : (
              <div className={look.fields}>
                {current.type === "text" && (
                  <>
                    <label className={look.wide}>
                      Texto
                      <input data-keep-case value={current.text ?? ""} maxLength={200} onChange={(event) => change(selected, { text: event.target.value })} />
                    </label>
                    <InsertField onInsert={(token) => change(selected, { text: `${current.text ?? ""}${token}`.slice(0, 200) }, null)} />
                    <p className={`${styles.hint} ${look.wide}`}>
                      Ex.: Leve {"{quantidade}"} por R$ {"{total}"}. Se faltar o valor de um campo no produto, a frase inteira não sai.
                    </p>
                  </>
                )}
                {current.type === "qr" && (
                  <>
                    <label className={look.wide}>
                      O que o QR Code abre
                      <select
                        value={current.qrKind}
                        onChange={(event) => {
                          const qrKind = event.target.value as LabelElement["qrKind"];
                          change(selected, { qrKind, text: qrKind === "link" ? "https://" : "", field: qrKind === "field" ? "product.barcode" : undefined, phone: undefined }, null);
                        }}
                      >
                        <option value="whatsapp">Conversa no WhatsApp da loja</option>
                        <option value="link">Um link</option>
                        <option value="field">Código do produto</option>
                      </select>
                    </label>
                    {current.qrKind === "field" && (
                      <label className={look.wide}>
                        Código
                        <select value={current.field} onChange={(event) => change(selected, { field: event.target.value })}>
                          <option value="product.barcode">Código de barras</option>
                          <option value="product.code">Código interno</option>
                        </select>
                      </label>
                    )}
                    {current.qrKind !== "field" && (
                      <>
                        {current.qrKind === "whatsapp" && (
                          <label className={look.wide}>
                            Número com DDD (vazio: o número conectado da filial)
                            <input inputMode="numeric" value={current.phone ?? ""} maxLength={20} placeholder="Número da filial"
                              onChange={(event) => change(selected, { phone: event.target.value.replace(/\D/g, "").slice(0, 13) || undefined })} />
                          </label>
                        )}
                        <label className={look.wide}>
                          {current.qrKind === "link" ? "Endereço do link" : "Mensagem já escrita (opcional)"}
                          <input data-keep-case value={current.text ?? ""} maxLength={300} onChange={(event) => change(selected, { text: event.target.value })} />
                        </label>
                        <InsertField onInsert={(token) => change(selected, { text: `${current.text ?? ""}${token}`.slice(0, 300) }, null)} />
                      </>
                    )}
                    {qrProblem(current) && <p className={`${styles.warning} ${look.wide}`}>{qrProblem(current)}</p>}
                    {smallQr(current) && (
                      <p className={`${styles.warning} ${look.wide}`}>Pequeno demais: o celular pode não ler. Aumente o QR Code ou encurte o texto.</p>
                    )}
                  </>
                )}
                {current.type === "barcode" && (
                  <>
                    <label>
                      Números embaixo
                      <select value={current.numbers ?? ""} onChange={(event) => change(selected, { numbers: (event.target.value || undefined) as LabelElement["numbers"] })}>
                        <option value="">Quando couber</option>
                        <option value="show">Sempre</option>
                        <option value="hide">Nunca</option>
                      </select>
                    </label>
                    {current.numbers !== "hide" && (
                      <label>
                        Tamanho dos números (pt)
                        <input type="number" min={3} max={40} step={0.5} value={number(current.fontSize, 7)}
                          onChange={(event) => change(selected, { fontSize: clamp(Number(event.target.value) || 7, 3, 40) })} />
                      </label>
                    )}
                  </>
                )}
                {current.type === "field" && (
                  <>
                    <label className={look.wide}>
                      Campo
                      <select value={current.field} onChange={(event) => change(selected, { field: event.target.value })}>
                        {Object.entries(FIELDS).map(([key, field]) => (
                          <option key={key} value={key}>{field.label}</option>
                        ))}
                      </select>
                    </label>
                    <label>
                      Texto antes
                      <input data-keep-case value={current.prefix ?? ""} maxLength={30} onChange={(event) => change(selected, { prefix: event.target.value })} />
                    </label>
                    <label>
                      Texto depois
                      <input data-keep-case value={current.suffix ?? ""} maxLength={30} onChange={(event) => change(selected, { suffix: event.target.value })} />
                    </label>
                  </>
                )}
                {current.type === "image" && (
                  <>
                    <label className={look.wide}>
                      Imagem
                      <select value={current.imageId ?? ""} onChange={(event) => change(selected, { imageId: event.target.value })}>
                        {images.map((image) => (
                          <option key={image.id} value={image.id}>{image.name}</option>
                        ))}
                      </select>
                    </label>
                    <label className={look.wide}>
                      Como ocupa a caixa
                      <select value={current.fit ?? ""} onChange={(event) => change(selected, { fit: (event.target.value || undefined) as LabelElement["fit"] })}>
                        <option value="">Inteira, sem cortar</option>
                        <option value="cover">Preenche a caixa e corta a sobra</option>
                        <option value="fill">Estica até preencher</option>
                      </select>
                    </label>
                    <button type="button" className={`secondary ${look.wide}`} disabled={stuck || !current.imageId} onClick={() => fitToImage(selected)}>Acertar a caixa à imagem</button>
                  </>
                )}
                {(current.type === "text" || current.type === "field") && (
                  <>
                    <label>
                      Tamanho da letra (pt)
                      <input type="number" min={3} max={300} step={0.5} value={number(current.fontSize, 10)}
                        onChange={(event) => change(selected, { fontSize: clamp(Number(event.target.value) || 10, 3, 300) })} />
                    </label>
                    <label>
                      Letra
                      <select value={current.font ?? "sans"} onChange={(event) => change(selected, { font: event.target.value as LabelElement["font"] })}>
                        <option value="sans">Sem serifa</option>
                        <option value="condensed">Estreita</option>
                        <option value="serif">Com serifa</option>
                        <option value="mono">Largura fixa</option>
                        <option value="poster">Cartaz (alta e grossa)</option>
                        <option value="black">Extra grossa</option>
                        <option value="wide">Larga</option>
                        <option value="script">Manuscrita</option>
                      </select>
                    </label>
                    <label>
                      Alinhamento
                      <select value={current.align ?? "left"} onChange={(event) => change(selected, { align: event.target.value as LabelElement["align"] })}>
                        <option value="left">À esquerda</option>
                        <option value="center">No centro</option>
                        <option value="right">À direita</option>
                      </select>
                    </label>
                    <label>
                      Posição na altura
                      <select value={current.valign ?? "top"} onChange={(event) => change(selected, { valign: event.target.value as LabelElement["valign"] })}>
                        <option value="top">Em cima</option>
                        <option value="middle">No meio</option>
                        <option value="bottom">Embaixo</option>
                      </select>
                    </label>
                    <ColorField label="Cor da letra" empty="Preto" value={current.color} onChange={(color) => change(selected, { color })} />
                    <ColorField label="Fundo" empty="Sem fundo" value={current.background} onChange={(background) => change(selected, { background })} />
                    <label>
                      Limite de linhas
                      <select value={current.maxLines ?? ""} onChange={(event) => change(selected, { maxLines: Number(event.target.value) || undefined })}>
                        <option value="">Sem limite</option>
                        {Array.from({ length: 10 }, (_, index) => index + 1).map((lines) => (
                          <option key={lines} value={lines}>{lines === 1 ? "1 linha" : `${lines} linhas`}</option>
                        ))}
                      </select>
                    </label>
                    <label>
                      Espaço entre letras (%)
                      <input type="number" min={-20} max={100} step={1} value={Math.round((current.spacing ?? 0) * 100)}
                        onChange={(event) => change(selected, { spacing: clamp(Number(event.target.value) || 0, -20, 100) / 100 || undefined })} />
                    </label>
                    <label>
                      Espaço entre linhas (%)
                      <input key={`${selected}:${current.lineHeight}`} type="number" min={70} max={300} step={5} defaultValue={Math.round((current.lineHeight ?? LINE_HEIGHT) * 100)}
                        onBlur={(event) => {
                          const normal = Math.round(LINE_HEIGHT * 100);
                          const value = clamp(Math.round(Number(event.target.value)) || normal, 70, 300);
                          event.target.value = String(value);
                          change(selected, { lineHeight: value === normal ? undefined : value / 100 });
                        }} />
                    </label>
                    <label>
                      Contorno da letra (mm)
                      <input type="number" min={0} max={3} step={0.1} value={number(current.outline, 0)}
                        onChange={(event) => change(selected, { outline: clamp(Number(event.target.value) || 0, 0, 3) || undefined })} />
                    </label>
                    {current.outline && (
                      <ColorField label="Cor do contorno" empty="Branco" value={current.outlineColor} onChange={(outlineColor) => change(selected, { outlineColor })} />
                    )}
                    {current.background && (
                      <label>
                        Canto arredondado (mm)
                        <input type="number" min={0} max={100} step={0.5} value={number(current.radius, 0)}
                          onChange={(event) => change(selected, { radius: clamp(Number(event.target.value) || 0, 0, 100) || undefined })} />
                      </label>
                    )}
                    <div className={look.checks}>
                      <label><input type="checkbox" checked={current.bold ?? false} onChange={(event) => change(selected, { bold: event.target.checked })} /> Negrito</label>
                      <label><input type="checkbox" checked={current.italic ?? false} onChange={(event) => change(selected, { italic: event.target.checked })} /> Itálico</label>
                      <label><input type="checkbox" checked={current.strike ?? false} onChange={(event) => change(selected, { strike: event.target.checked || undefined })} /> Riscado</label>
                      <label><input type="checkbox" checked={current.underline ?? false} onChange={(event) => change(selected, { underline: event.target.checked || undefined })} /> Sublinhado</label>
                      <label><input type="checkbox" checked={current.upper ?? false} onChange={(event) => change(selected, { upper: event.target.checked || undefined })} /> Maiúsculas</label>
                      <label title="Diminui a letra até o texto caber na caixa"><input type="checkbox" checked={current.shrink ?? false} onChange={(event) => change(selected, { shrink: event.target.checked || undefined })} /> Ajustar letra à caixa</label>
                      {current.type === "field" && FIELDS[current.field ?? ""]?.kind === "money" && (
                        <label><input type="checkbox" checked={current.smallCents ?? false} onChange={(event) => change(selected, { smallCents: event.target.checked })} /> Centavos menores</label>
                      )}
                      {current.type === "field" && FIELDS[current.field ?? ""]?.kind === "money" && (
                        <label><input type="checkbox" checked={current.smallPrefix ?? false} onChange={(event) => change(selected, { smallPrefix: event.target.checked || undefined })} /> Texto antes menor</label>
                      )}
                      <button type="button" className="secondary" onClick={() => change(selected, { color: "#ffffff", background: "#000000" })}>
                        Letra branca em fundo preto
                      </button>
                    </div>
                  </>
                )}
                {current.type === "shape" && (
                  <label className={look.wide}>
                    Forma
                    <select value={current.shape} onChange={(event) => change(selected, { shape: event.target.value as LabelShape })}>
                      {SHAPES.map(([value, text]) => <option key={value} value={value}>{text}</option>)}
                    </select>
                  </label>
                )}
                {(current.type === "line" || current.type === "rect" || current.type === "shape") && (
                  <>
                    <label>
                      {current.type === "line" ? "Espessura do traço (mm)" : "Contorno (mm, 0 é sem)"}
                      <input type="number" min={current.type === "line" ? 0.1 : 0} max={5} step={0.1} value={number(current.stroke, 0.3)}
                        onChange={(event) => change(selected, { stroke: clamp(Number(event.target.value) || 0, current.type === "line" ? 0.1 : 0, 5) })} />
                    </label>
                    <ColorField label="Cor do traço" empty="Preto" value={current.color} onChange={(color) => change(selected, { color })} />
                    <label>
                      Tipo do traço
                      <select value={current.dash ?? ""} onChange={(event) => change(selected, { dash: (event.target.value || undefined) as LabelElement["dash"] })}>
                        <option value="">Contínuo</option>
                        <option value="dashed">Tracejado</option>
                        <option value="dotted">Pontilhado</option>
                      </select>
                    </label>
                  </>
                )}
                {(current.type === "rect" || current.type === "shape") && (
                  <ColorField label="Preenchimento" empty="Sem cor" value={current.background} onChange={(background) => change(selected, { background })} />
                )}
                {current.type === "rect" && (
                  <>
                    <label>
                      Canto arredondado (mm)
                      <input type="number" min={0} max={100} step={0.5} value={number(current.radius, 0)}
                        onChange={(event) => change(selected, { radius: clamp(Number(event.target.value) || 0, 0, 100) || undefined })} />
                    </label>
                  </>
                )}
                {current.type !== "barcode" && current.type !== "qr" && (
                  <label>
                    Transparência (%)
                    <input type="number" min={0} max={90} step={5} value={Math.round((1 - (current.opacity ?? 1)) * 100)}
                      onChange={(event) => {
                        const clear = clamp(Math.round(Number(event.target.value) || 0), 0, 90);
                        change(selected, { opacity: clear === 0 ? undefined : (100 - clear) / 100 });
                      }} />
                  </label>
                )}
                <label>
                  Nome na lista de camadas
                  <input value={current.name ?? ""} maxLength={40} data-keep-case placeholder={TYPE_NAMES[current.type]} onChange={(event) => change(selected, { name: event.target.value || undefined })} />
                </label>
                <label className={look.wide}>
                  Quando mostrar
                  <select value={current.showWhen ?? ""} onChange={(event) => change(selected, { showWhen: (event.target.value || undefined) as LabelElement["showWhen"] })}>
                    <option value="">Sempre</option>
                    {SHOW_WHEN.map(([value, text]) => (
                      <option key={value} value={value}>{text}</option>
                    ))}
                  </select>
                </label>
                {(["x", "y", "w", "h"] as const).map((key) => (
                  <label key={key}>
                    {{ x: "Esquerda (mm)", y: "Topo (mm)", w: "Largura (mm)", h: "Altura (mm)" }[key]}
                    <input type="number" min={0} step={0.5} value={current[key]} disabled={stuck}
                      onChange={(event) => change(selected, fit({ ...current, [key]: Number(event.target.value) || 0 }), `${selected}:${key}`)} />
                  </label>
                ))}
                <label>
                  Inclinação (graus)
                  <input type="number" min={-45} max={45} step={1} value={number(current.tilt, 0)} disabled={stuck}
                    onChange={(event) => change(selected, { tilt: clamp(Number(event.target.value) || 0, -45, 45) || undefined })} />
                </label>
                <div className={look.checks}>
                  <button type="button" className="secondary" disabled={stuck} onClick={() => change(selected, turnElement(current, label), null)}>Girar 90°</button>
                  <button type="button" className="secondary" onClick={() => reorder([selected], 1)} disabled={selected === elements.length - 1}>Trazer para a frente</button>
                  <button type="button" className="secondary" onClick={() => reorder([selected], -1)} disabled={selected === 0}>Enviar para trás</button>
                  <button type="button" className="secondary" disabled={stuck} onClick={remove}>Tirar da etiqueta</button>
                </div>
                {stuck && <p className={`${styles.hint} ${look.wide}`}>Travado: destrave em Camadas para mover ou tirar.</p>}
              </div>
            )}
          </fieldset>

          <Layers
            elements={elements}
            selected={marked}
            onSelect={(index, add) => select(!add ? [index] : marked.includes(index) ? marked.filter((at) => at !== index) : [...marked, index])}
            onHide={(index, hidden) => change(index, { hidden: hidden || undefined }, null)}
            onLock={lock}
            onMove={(index, step) => reorder([index], step)}
          />

          <ProductPreview width={sheet.label_width} height={sheet.label_height} elements={elements} branches={branches} />

          <fieldset className={styles.fieldset}>
            <legend>Folha e etiqueta</legend>
            <div className={look.fields}>
              <label className={look.wide}>
                Começar de um formato pronto
                <select
                  value=""
                  onChange={(event) => {
                    const preset = PRESETS[Number(event.target.value)];
                    if (preset) update((doc) => ({ ...doc, sheet: preset.sheet }));
                  }}
                >
                  <option value="">Escolha para preencher as medidas…</option>
                  {PRESETS.map((preset, index) => (
                    <option key={preset.name} value={index}>{preset.name}</option>
                  ))}
                </select>
              </label>
              {SHEET_FIELDS.map(([field, label, step]) => (
                <label key={field}>
                  {label}
                  <input type="number" min={field === "columns" || field === "rows" ? 1 : 0} step={step} value={sheet[field]}
                    onChange={(event) => setSheetField(field, event.target.value)} />
                </label>
              ))}
            </div>
            {problem ? (
              <p className={styles.warning}>As etiquetas não cabem na folha. {problem}</p>
            ) : (
              <p className={styles.hint}>
                {sheet.columns * sheet.rows} etiqueta(s) por folha. As medidas das folhas mudam de marca para marca: confira com a régua e
                faça um teste em papel comum antes de usar a folha de etiquetas.
              </p>
            )}
            <svg
              className={look.sheet}
              width={sheet.page_width * sheetScale}
              height={sheet.page_height * sheetScale}
              viewBox={`0 0 ${sheet.page_width} ${sheet.page_height}`}
              role="img"
              aria-label="Posição das etiquetas na folha"
            >
              {labelPositions(sheet).map((position, index) => (
                <rect key={index} x={position.left} y={position.top} width={sheet.label_width} height={sheet.label_height}
                  fill="#f3ede4" stroke="#b4532a" strokeWidth={0.4 / Math.max(sheetScale, 0.2)} />
              ))}
            </svg>
          </fieldset>
        </div>
      </div>
    </div>
  );
}
