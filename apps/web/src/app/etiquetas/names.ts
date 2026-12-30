import { FIELDS, type ElementType, type LabelElement, type LabelShape } from "./label";

export const TYPE_NAMES: Record<ElementType, string> = {
  text: "Texto",
  field: "Campo",
  image: "Imagem",
  barcode: "Código de barras",
  line: "Linha",
  rect: "Retângulo",
  qr: "QR Code",
  shape: "Forma",
};

export const SHAPES: [LabelShape, string][] = [
  ["ellipse", "Círculo"],
  ["star", "Estrela"],
  ["burst", "Estrela de oferta"],
  ["ribbon", "Faixa"],
  ["balloon", "Balão"],
];

/** Nome do elemento na lista de camadas: o que a pessoa deu, ou o tipo com o texto ou o campo. */
export function layerName(element: LabelElement): string {
  const type = SHAPES.find(([shape]) => element.type === "shape" && shape === element.shape)?.[1] ?? TYPE_NAMES[element.type];
  const detail = element.type === "text" ? element.text : element.type === "field" ? FIELDS[element.field ?? ""]?.label : "";
  if (element.name) return element.type === "text" && element.group ? `${element.name}: ${element.text}` : element.name;
  return detail ? `${type}: ${detail}` : type;
}
