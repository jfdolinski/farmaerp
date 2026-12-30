import type { LabelElement } from "./label";

/** Contas do editor de etiquetas, sem nada do navegador. Medidas em milímetros. */

export interface LabelSize {
  width: number;
  height: number;
}

export const clamp = (value: number, min: number, max: number) => Math.min(Math.max(value, min), Math.max(min, max));

/** Mantém o elemento dentro da etiqueta. */
export function fitElement(element: LabelElement, label: LabelSize): LabelElement {
  const w = clamp(element.w, 0.5, label.width);
  const h = clamp(element.h, 0.5, label.height);
  return { ...element, w, h, x: clamp(element.x, 0, label.width - w), y: clamp(element.y, 0, label.height - h) };
}

/** Gira 90 graus em volta do centro: a área ocupada troca largura por altura. */
export function turnElement(element: LabelElement, label: LabelSize): LabelElement {
  const turn = (((element.turn ?? 0) + 90) % 360) as 0 | 90 | 180 | 270;
  const { x, y, w, h } = element;
  return fitElement({ ...element, turn: turn === 0 ? undefined : turn, x: x + (w - h) / 2, y: y + (h - w) / 2, w: h, h: w }, label);
}

/** O que dá para desfazer. tag junta alterações seguidas do mesmo gesto (arrastar, digitar) num passo só. */
export interface History<T> {
  past: T[];
  now: T;
  future: T[];
  tag: string | null;
}

const MAX_STEPS = 100;

export const startHistory = <T>(now: T): History<T> => ({ past: [], now, future: [], tag: null });

export function commit<T>(history: History<T>, now: T, tag: string | null = null): History<T> {
  if (now === history.now) return history;
  if (tag !== null && tag === history.tag) return { ...history, now, future: [] };
  return { past: [...history.past, history.now].slice(-MAX_STEPS), now, future: [], tag };
}

export function undo<T>(history: History<T>): History<T> {
  const now = history.past.at(-1);
  if (now === undefined) return history;
  return { past: history.past.slice(0, -1), now, future: [history.now, ...history.future], tag: null };
}

export function redo<T>(history: History<T>): History<T> {
  const [now, ...future] = history.future;
  if (now === undefined) return history;
  return { past: [...history.past, history.now], now, future, tag: null };
}

export interface Box {
  x: number;
  y: number;
  w: number;
  h: number;
}

/** A menor área que contém todos. */
export function bounds(boxes: Box[]): Box {
  const x = Math.min(...boxes.map((box) => box.x));
  const y = Math.min(...boxes.map((box) => box.y));
  return { x, y, w: Math.max(...boxes.map((box) => box.x + box.w)) - x, h: Math.max(...boxes.map((box) => box.y + box.h)) - y };
}

export type Align = "left" | "center" | "right" | "top" | "middle" | "bottom";

/** Alinha os marcados: um só, pela etiqueta; vários, pela área que eles ocupam juntos. */
export function alignElements(elements: LabelElement[], selected: number[], how: Align, label: LabelSize): LabelElement[] {
  const chosen = elements.filter((_, index) => selected.includes(index));
  if (chosen.length === 0) return elements;
  const area = chosen.length === 1 ? { x: 0, y: 0, w: label.width, h: label.height } : bounds(chosen);
  const place = (element: LabelElement): Partial<LabelElement> => {
    if (how === "left") return { x: area.x };
    if (how === "center") return { x: area.x + (area.w - element.w) / 2 };
    if (how === "right") return { x: area.x + area.w - element.w };
    if (how === "top") return { y: area.y };
    if (how === "middle") return { y: area.y + (area.h - element.h) / 2 };
    return { y: area.y + area.h - element.h };
  };
  return elements.map((element, index) => (selected.includes(index) ? { ...element, ...place(element) } : element));
}

/** Deixa o mesmo espaço entre os marcados (três ou mais), sem mexer no primeiro nem no último. */
export function distributeElements(elements: LabelElement[], selected: number[], axis: "x" | "y"): LabelElement[] {
  if (selected.length < 3) return elements;
  const size = axis === "x" ? "w" : "h";
  const order = [...selected].sort((a, b) => elements[a][axis] + elements[a][size] / 2 - (elements[b][axis] + elements[b][size] / 2));
  const area = bounds(order.map((index) => elements[index]));
  const gap = (area[size] - order.reduce((total, index) => total + elements[index][size], 0)) / (order.length - 1);
  const result = [...elements];
  let at = area[axis];
  for (const index of order) {
    result[index] = { ...elements[index], [axis]: at };
    at += elements[index][size] + gap;
  }
  return result;
}

/** Linhas em que o elemento gruda: as bordas e o meio da etiqueta e dos outros elementos. */
export function snapLines(elements: LabelElement[], moving: number[], label: LabelSize): { x: number[]; y: number[] } {
  const others = elements.filter((_, index) => !moving.includes(index));
  const lines = (length: number, start: "x" | "y", size: "w" | "h") => [
    0,
    length / 2,
    length,
    ...others.flatMap((element) => [element[start], element[start] + element[size] / 2, element[start] + element[size]]),
  ];
  return { x: lines(label.width, "x", "w"), y: lines(label.height, "y", "h") };
}

/** A linha mais perto de algum dos pontos, dentro da distância: quanto andar até ela. */
export function snap(points: number[], lines: number[], distance: number): { shift: number; line: number } | null {
  let best: { shift: number; line: number } | null = null;
  for (const point of points) {
    for (const line of lines) {
      const shift = line - point;
      if (Math.abs(shift) <= distance && (best === null || Math.abs(shift) < Math.abs(best.shift))) best = { shift, line };
    }
  }
  return best;
}

export interface MagnetOptions {
  /** Distância em mm em que o elemento gruda numa linha; 0 desliga o ímã. */
  distance: number;
  /** De quanto em quanto anda, em mm. */
  step: number;
}

const toStep = (value: number, step: number) => Math.round(value / step) * step;

/** Move os marcados juntos, sem sair da etiqueta, e diz em que linhas grudaram. */
export function moveElements(
  elements: LabelElement[],
  selected: number[],
  delta: { x: number; y: number },
  label: LabelSize,
  { distance, step }: MagnetOptions,
): { elements: LabelElement[]; guides: { x: number[]; y: number[] } } {
  const area = bounds(selected.map((index) => elements[index]));
  const lines = snapLines(elements, selected, label);
  const guides: { x: number[]; y: number[] } = { x: [], y: [] };
  const axis = (key: "x" | "y", size: "w" | "h", length: number) => {
    const raw = area[key] + delta[key];
    const stuck = distance > 0 ? snap([raw, raw + area[size] / 2, raw + area[size]], lines[key], distance) : null;
    const at = clamp(stuck ? raw + stuck.shift : toStep(raw, step), 0, length - area[size]);
    // Mostra todas as linhas em que ele ficou, não só a que puxou.
    const touches = (line: number) => [at, at + area[size] / 2, at + area[size]].some((point) => Math.abs(point - line) < 0.001);
    if (stuck) guides[key].push(...new Set(lines[key].filter(touches)));
    return at - area[key];
  };
  const x = axis("x", "w", label.width);
  const y = axis("y", "h", label.height);
  return {
    elements: elements.map((element, index) => (selected.includes(index) ? { ...element, x: element.x + x, y: element.y + y } : element)),
    guides,
  };
}

/** Lados que a alça puxa: n, s, e e w, como nos pontos cardeais. */
export type Handle = "n" | "s" | "e" | "w" | "ne" | "nw" | "se" | "sw";
export const HANDLES: Handle[] = ["nw", "n", "ne", "e", "se", "s", "sw", "w"];

/** Puxa um lado ou canto: o lado oposto fica parado. */
export function resizeElement(
  elements: LabelElement[],
  index: number,
  handle: Handle,
  delta: { x: number; y: number },
  label: LabelSize,
  { distance, step }: MagnetOptions,
): { elements: LabelElement[]; guides: { x: number[]; y: number[] } } {
  const element = elements[index];
  const lines = snapLines(elements, [index], label);
  const guides: { x: number[]; y: number[] } = { x: [], y: [] };
  const edge = (key: "x" | "y", raw: number, min: number, max: number) => {
    const stuck = distance > 0 ? snap([raw], lines[key], distance) : null;
    const at = clamp(stuck ? stuck.line : toStep(raw, step), min, max);
    if (stuck && at === stuck.line) guides[key].push(at);
    return at;
  };
  let { x, y, w, h } = element;
  if (handle.includes("e")) w = edge("x", x + w + delta.x, x + 0.5, label.width) - x;
  if (handle.includes("w")) {
    const right = x + w;
    x = edge("x", x + delta.x, 0, right - 0.5);
    w = right - x;
  }
  if (handle.includes("s")) h = edge("y", y + h + delta.y, y + 0.5, label.height) - y;
  if (handle.includes("n")) {
    const base = y + h;
    y = edge("y", y + delta.y, 0, base - 0.5);
    h = base - y;
  }
  return { elements: elements.map((item, at) => (at === index ? { ...item, x, y, w, h } : item)), guides };
}

/** Os índices e todos os que estão nos mesmos grupos, na ordem da etiqueta. */
export function withGroups(elements: LabelElement[], indexes: number[]): number[] {
  const groups = new Set(indexes.flatMap((index) => elements[index]?.group ?? []));
  return elements.flatMap((element, index) => (indexes.includes(index) || (element.group !== undefined && groups.has(element.group)) ? [index] : []));
}

/** O menor número de grupo ainda sem uso. */
export function freeGroup(elements: LabelElement[]): number {
  const used = new Set(elements.map((element) => element.group));
  let group = 1;
  while (used.has(group)) group += 1;
  return group;
}

/** Junta os marcados num grupo só; group undefined desfaz. */
export const setGroup = (elements: LabelElement[], selected: number[], group: number | undefined): LabelElement[] =>
  elements.map((element, index) => (selected.includes(index) ? { ...element, group } : element));

/** Cópias prontas para entrar na etiqueta: destravadas, e cada grupo com número novo, para não se juntar ao original. */
export function freshCopies(copies: LabelElement[], existing: LabelElement[]): LabelElement[] {
  const numbers = new Map<number, number>();
  const taken = [...existing];
  return copies.map((copy) => {
    let group: number | undefined;
    if (copy.group !== undefined) {
      group = numbers.get(copy.group);
      if (group === undefined) {
        group = freeGroup(taken);
        numbers.set(copy.group, group);
        taken.push({ ...copy, group });
      }
    }
    return { ...copy, group, locked: undefined };
  });
}

/** Sobe (1) ou desce (-1) os marcados uma camada, sem trocar a ordem entre eles. */
export function reorderElements(elements: LabelElement[], selected: number[], step: 1 | -1): { elements: LabelElement[]; selected: number[] } {
  const list = elements.map((element, index) => ({ element, marked: selected.includes(index) }));
  const order = list.map((_, index) => (step === 1 ? list.length - 1 - index : index));
  for (const index of order) {
    const target = index + step;
    if (list[index].marked && list[target] && !list[target].marked) [list[index], list[target]] = [list[target], list[index]];
  }
  const next = list.flatMap((item, index) => (item.marked ? [index] : []));
  if (list.every((item, index) => item.element === elements[index])) return { elements, selected: next };
  return { elements: list.map((item) => item.element), selected: next };
}

/** Acerta a altura da caixa pela proporção da imagem (largura ÷ altura), sem sair da etiqueta. */
export function matchRatio(element: LabelElement, ratio: number, label: LabelSize): LabelElement {
  const seen = element.turn === 90 || element.turn === 270 ? 1 / ratio : ratio;
  const w = Math.min(element.w, label.height * seen);
  return fitElement({ ...element, w, h: w / seen }, label);
}
