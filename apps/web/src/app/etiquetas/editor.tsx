"use client";

import { useEffect, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { saveTemplate } from "./actions";
import { ColorField } from "./color-field";
import { clamp, fitElement, turnElement } from "./editor-logic";
import look from "./etiquetas.module.css";
import {
  FIELDS,
  labelPositions,
  PRESETS,
  SAMPLE_DATA,
  sheetProblem,
  type ElementType,
  type LabelElement,
  type LabelImage,
  type LabelSheet,
  type LabelTemplate,
} from "./label";
import { LabelView } from "./label-view";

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
const TYPE_NAMES: Record<ElementType, string> = {
  text: "Texto",
  field: "Campo",
  image: "Imagem",
  barcode: "Código de barras",
  line: "Linha",
  rect: "Retângulo",
};
const round = (value: number) => Math.round(value * 2) / 2;
const localError = (message: string, action: string): ApiError => ({ code: "FA355", message, action, retryable: false, traceId: null });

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
  index: number;
  mode: "move" | "resize";
  startX: number;
  startY: number;
  origin: LabelElement;
}

/** Editor de um modelo: a folha, a etiqueta em tamanho ampliado e as propriedades do elemento marcado. */
export function TemplateEditor({
  template,
  images: initialImages,
  onClose,
}: {
  template: LabelTemplate;
  images: LabelImage[];
  onClose: (saved: boolean) => void;
}) {
  const [name, setName] = useState(template.name);
  const [active, setActive] = useState(template.is_active);
  const [sheet, setSheet] = useState<LabelSheet>(() => {
    const { page_width, page_height, margin_top, margin_left, columns, rows, label_width, label_height, gap_x, gap_y } = template;
    return { page_width, page_height, margin_top, margin_left, columns, rows, label_width, label_height, gap_x, gap_y };
  });
  const [elements, setElements] = useState<LabelElement[]>(template.elements);
  const [selected, setSelected] = useState<number | null>(null);
  const [images, setImages] = useState(initialImages);
  const [error, setError] = useState<ApiError | undefined>();
  const [pending, startTransition] = useTransition();
  const [uploading, setUploading] = useState(false);
  const drag = useRef<Drag | null>(null);
  const file = useRef<HTMLInputElement>(null);

  // A etiqueta ampliada para caber na área de edição, sem passar de 8 vezes.
  const zoom = clamp(Math.min(640 / (sheet.label_width * PX_PER_MM), 420 / (sheet.label_height * PX_PER_MM)), 0.5, 8);
  const px = (value: number) => value * PX_PER_MM * zoom;
  const current = selected === null ? null : (elements[selected] ?? null);
  const problem = sheetProblem(sheet);

  const change = (index: number, patch: Partial<LabelElement>) =>
    setElements((list) => list.map((element, at) => (at === index ? { ...element, ...patch } : element)));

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
    const byType: Record<ElementType, Partial<LabelElement>> = {
      text: { text: "Texto", fontSize: 10, font: "sans", align: "left", bold: false, italic: false },
      field: { field: "product.name", prefix: "", suffix: "", fontSize: 10, font: "sans", align: "left", bold: false, italic: false, smallCents: false },
      image: { w: Math.min(15, sheet.label_width - 1), h: Math.min(15, sheet.label_height - 1) },
      barcode: { h: Math.min(12, sheet.label_height - 1) },
      line: { h: 0.5, stroke: 0.3 },
      rect: { w: Math.min(20, sheet.label_width - 1), h: Math.min(10, sheet.label_height - 1), stroke: 0.3 },
    };
    setElements((list) => [...list, fit({ type, ...base, ...byType[type], ...extra })]);
    setSelected(elements.length);
  }

  function remove(index: number) {
    setElements((list) => list.filter((_, at) => at !== index));
    setSelected(null);
  }

  /** Muda a ordem: o que vem depois fica por cima. */
  function reorder(index: number, step: number) {
    const target = index + step;
    if (target < 0 || target >= elements.length) return;
    setElements((list) => {
      const next = [...list];
      [next[index], next[target]] = [next[target], next[index]];
      return next;
    });
    setSelected(target);
  }

  function pointerDown(event: React.PointerEvent, index: number, mode: Drag["mode"]) {
    event.stopPropagation();
    event.currentTarget.setPointerCapture(event.pointerId);
    drag.current = { index, mode, startX: event.clientX, startY: event.clientY, origin: elements[index] };
    setSelected(index);
  }

  function pointerMove(event: React.PointerEvent) {
    const state = drag.current;
    if (!state) return;
    const dx = (event.clientX - state.startX) / (PX_PER_MM * zoom);
    const dy = (event.clientY - state.startY) / (PX_PER_MM * zoom);
    const { origin } = state;
    change(
      state.index,
      state.mode === "move"
        ? fit({ ...origin, x: round(origin.x + dx), y: round(origin.y + dy) })
        : {
            w: clamp(round(origin.w + dx), 0.5, sheet.label_width - origin.x),
            h: clamp(round(origin.h + dy), 0.5, sheet.label_height - origin.y),
          },
    );
  }

  // Teclado: setas movem meio milímetro (com Shift, 5 mm) e Delete tira o elemento marcado.
  useEffect(() => {
    function key(event: KeyboardEvent) {
      const target = event.target as HTMLElement | null;
      if (selected === null || !elements[selected] || (target && /^(INPUT|SELECT|TEXTAREA)$/.test(target.tagName))) return;
      const step = event.shiftKey ? 5 : 0.5;
      const moves: Record<string, [number, number]> = { ArrowLeft: [-step, 0], ArrowRight: [step, 0], ArrowUp: [0, -step], ArrowDown: [0, step] };
      const element = elements[selected];
      if (event.key === "Delete") {
        event.preventDefault();
        remove(selected);
      } else if (moves[event.key]) {
        event.preventDefault();
        change(selected, fit({ ...element, x: element.x + moves[event.key][0], y: element.y + moves[event.key][1] }));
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
    setSheet((before) => ({ ...before, [field]: field === "columns" || field === "rows" ? Math.max(1, Math.round(number)) : number }));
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
            <button type="button" disabled={uploading} onClick={() => file.current?.click()}>
              {uploading ? "Enviando…" : "+ Imagem"}
            </button>
            <button type="button" onClick={() => add("line")}>+ Linha</button>
            <button type="button" onClick={() => add("rect")}>+ Retângulo</button>
            <input
              ref={file}
              type="file"
              accept="image/jpeg,image/png,image/webp"
              hidden
              aria-label="Imagem para a etiqueta"
              onChange={(event) => void upload(event.target.files?.[0])}
            />
          </div>
          <div className={look.canvasWrap} onPointerDown={() => setSelected(null)}>
            <div
              className={look.canvas}
              style={{ width: px(sheet.label_width), height: px(sheet.label_height) }}
              onPointerMove={pointerMove}
              onPointerUp={() => (drag.current = null)}
              onPointerCancel={() => (drag.current = null)}
              aria-label="Etiqueta em edição"
            >
              <div className={look.scaled} style={{ transform: `scale(${zoom})` }}>
                <LabelView width={sheet.label_width} height={sheet.label_height} elements={elements} data={SAMPLE_DATA} />
              </div>
              {elements.map((element, index) => (
                <div
                  key={index}
                  className={`${look.box} ${index === selected ? look.selected : ""}`}
                  style={{ left: px(element.x), top: px(element.y), width: px(element.w), height: px(element.h), transform: element.tilt ? `rotate(${element.tilt}deg)` : undefined }}
                  onPointerDown={(event) => pointerDown(event, index, "move")}
                  role="button"
                  tabIndex={0}
                  aria-label={`${TYPE_NAMES[element.type]} ${index + 1}`}
                  onFocus={() => setSelected(index)}
                >
                  {index === selected && <span className={look.handle} onPointerDown={(event) => pointerDown(event, index, "resize")} />}
                </div>
              ))}
            </div>
          </div>
          <p className={styles.hint}>
            A etiqueta aparece ampliada {zoom.toLocaleString("pt-BR", { maximumFractionDigits: 1 })} vezes, com dados de exemplo. Arraste para mover e
            puxe o canto para mudar o tamanho; as setas do teclado movem meio milímetro e Delete tira o elemento.
          </p>
        </div>

        <div className={styles.stack}>
          <fieldset className={styles.fieldset}>
            <legend>{current && selected !== null ? `${TYPE_NAMES[current.type]} ${selected + 1}` : "Elemento"}</legend>
            {!current || selected === null ? (
              <p className={styles.hint}>Clique em um elemento da etiqueta para alterar, ou inclua um pelos botões acima.</p>
            ) : (
              <div className={look.fields}>
                {current.type === "text" && (
                  <label className={look.wide}>
                    Texto
                    <input data-keep-case value={current.text ?? ""} maxLength={200} onChange={(event) => change(selected, { text: event.target.value })} />
                  </label>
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
                  <label className={look.wide}>
                    Imagem
                    <select value={current.imageId ?? ""} onChange={(event) => change(selected, { imageId: event.target.value })}>
                      {images.map((image) => (
                        <option key={image.id} value={image.id}>{image.name}</option>
                      ))}
                    </select>
                  </label>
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
                {(current.type === "line" || current.type === "rect") && (
                  <>
                    <label>
                      {current.type === "rect" ? "Contorno (mm, 0 é sem)" : "Espessura do traço (mm)"}
                      <input type="number" min={current.type === "rect" ? 0 : 0.1} max={5} step={0.1} value={number(current.stroke, 0.3)}
                        onChange={(event) => change(selected, { stroke: clamp(Number(event.target.value) || 0, current.type === "rect" ? 0 : 0.1, 5) })} />
                    </label>
                    <ColorField label="Cor do traço" empty="Preto" value={current.color} onChange={(color) => change(selected, { color })} />
                  </>
                )}
                {current.type === "rect" && (
                  <>
                    <ColorField label="Preenchimento" empty="Sem cor" value={current.background} onChange={(background) => change(selected, { background })} />
                    <label>
                      Canto arredondado (mm)
                      <input type="number" min={0} max={100} step={0.5} value={number(current.radius, 0)}
                        onChange={(event) => change(selected, { radius: clamp(Number(event.target.value) || 0, 0, 100) || undefined })} />
                    </label>
                  </>
                )}
                {(["x", "y", "w", "h"] as const).map((key) => (
                  <label key={key}>
                    {{ x: "Esquerda (mm)", y: "Topo (mm)", w: "Largura (mm)", h: "Altura (mm)" }[key]}
                    <input type="number" min={0} step={0.5} value={current[key]}
                      onChange={(event) => change(selected, fit({ ...current, [key]: Number(event.target.value) || 0 }))} />
                  </label>
                ))}
                <label>
                  Inclinação (graus)
                  <input type="number" min={-45} max={45} step={1} value={number(current.tilt, 0)}
                    onChange={(event) => change(selected, { tilt: clamp(Number(event.target.value) || 0, -45, 45) || undefined })} />
                </label>
                <div className={look.checks}>
                  <button type="button" className="secondary" onClick={() => change(selected, turnElement(current, label))}>Girar 90°</button>
                  <button type="button" className="secondary" onClick={() => reorder(selected, 1)} disabled={selected === elements.length - 1}>Trazer para a frente</button>
                  <button type="button" className="secondary" onClick={() => reorder(selected, -1)} disabled={selected === 0}>Enviar para trás</button>
                  <button type="button" className="secondary" onClick={() => remove(selected)}>Tirar da etiqueta</button>
                </div>
              </div>
            )}
          </fieldset>

          <fieldset className={styles.fieldset}>
            <legend>Folha e etiqueta</legend>
            <div className={look.fields}>
              <label className={look.wide}>
                Começar de um formato pronto
                <select
                  value=""
                  onChange={(event) => {
                    const preset = PRESETS[Number(event.target.value)];
                    if (preset) setSheet(preset.sheet);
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
