/** Selos prontos: cada um é um grupo de elementos comuns, que dá para mudar depois. Só valores e contas. */
import type { LabelElement } from "./label";

const RED = "#d32f2f";
const YELLOW = "#ffd600";
const GREEN = "#2e7d32";
type Box = [x: number, y: number, w: number, h: number];
const write = (text: string, [x, y, w, h]: Box, fontSize: number, extra: Partial<LabelElement> = {}): LabelElement => ({
  type: "text", text, x, y, w, h, fontSize, font: "black", align: "center", bold: true, italic: false, valign: "middle", shrink: true, maxLines: 1, ...extra,
});

export interface Seal {
  name: string;
  /** Quando sai e para que serve, para a dica do botão. */
  about: string;
  width: number;
  height: number;
  elements: LabelElement[];
}

export const SEALS: Seal[] = [
  {
    name: "Oferta",
    about: "Sai só no produto com desconto.",
    width: 30,
    height: 30,
    elements: [
      { type: "shape", shape: "burst", x: 0, y: 0, w: 30, h: 30, stroke: 0, background: RED, showWhen: "discount" },
      write("OFERTA", [4, 10, 22, 10], 14, { color: "#ffffff", tilt: -12, showWhen: "discount" }),
    ],
  },
  {
    name: "Leve e pague",
    about: "Sai só no produto com leve e pague, com as quantidades dele.",
    width: 34,
    height: 27,
    elements: [
      { type: "shape", shape: "balloon", x: 0, y: 0, w: 34, h: 27, stroke: 0, background: YELLOW, showWhen: "take_pay" },
      write("LEVE {quantidade}", [2, 1.5, 30, 9], 16, { showWhen: "take_pay" }),
      write("PAGUE {pague}", [2, 10.5, 30, 9], 16, { color: RED, showWhen: "take_pay" }),
    ],
  },
  {
    name: "Genérico",
    about: "Sai em todos os produtos do modelo: use só em etiqueta de genéricos.",
    width: 42,
    height: 14,
    elements: [
      { type: "rect", x: 0, y: 0, w: 42, h: 14, stroke: 0, background: YELLOW },
      write("G", [1, 0.5, 11, 13], 34, { color: "#1565c0" }),
      write("MEDICAMENTO", [13, 2, 28, 5], 9, { font: "sans", align: "left" }),
      write("GENÉRICO", [13, 7, 28, 5], 9, { font: "sans", align: "left" }),
    ],
  },
  {
    name: "Novidade",
    about: "Sai em todos os produtos do modelo.",
    width: 44,
    height: 11,
    elements: [
      { type: "shape", shape: "ribbon", x: 0, y: 0, w: 44, h: 11, stroke: 0, background: GREEN },
      write("NOVIDADE", [6, 1, 32, 9], 15, { color: "#ffffff" }),
    ],
  },
];

/** O selo no tamanho da etiqueta (até metade da largura e da altura dela), no canto de cima, à esquerda. */
export function sealElements(seal: Seal, label: { width: number; height: number }, group: number): LabelElement[] {
  const scale = Math.min((label.width * 0.5) / seal.width, (label.height * 0.5) / seal.height);
  const size = (value: number) => Math.round(value * scale * 100) / 100;
  return seal.elements.map((element) => ({
    ...element,
    x: size(element.x),
    y: size(element.y),
    w: size(element.w),
    h: size(element.h),
    ...(element.fontSize ? { fontSize: Math.min(300, Math.max(3, Math.round(element.fontSize * scale * 2) / 2)) } : null),
    group,
    name: `Selo ${seal.name}`,
  }));
}
