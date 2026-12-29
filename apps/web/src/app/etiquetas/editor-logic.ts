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
