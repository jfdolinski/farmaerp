/** Modelos prontos: ponto de partida para um modelo novo. Só valores, para o teste conferir as medidas. */
import type { LabelElement, LabelSheet } from "./label";

const RED = "#d32f2f";
const YELLOW = "#ffd600";
// As mesmas medidas dos formatos prontos (PRESETS).
const SHELF: LabelSheet = { page_width: 210, page_height: 297, margin_top: 8.8, margin_left: 7.2, columns: 3, rows: 11, label_width: 63.5, label_height: 25.4, gap_x: 2.5, gap_y: 0 };
const WIDE: LabelSheet = { page_width: 210, page_height: 297, margin_top: 15.1, margin_left: 4.7, columns: 2, rows: 7, label_width: 99, label_height: 38.1, gap_x: 2.6, gap_y: 0 };
const ROLL: LabelSheet = { page_width: 100, page_height: 50, margin_top: 0, margin_left: 0, columns: 1, rows: 1, label_width: 100, label_height: 50, gap_x: 0, gap_y: 0 };
const POSTER: LabelSheet = { page_width: 210, page_height: 297, margin_top: 0, margin_left: 0, columns: 1, rows: 1, label_width: 210, label_height: 297, gap_x: 0, gap_y: 0 };
type Box = [x: number, y: number, w: number, h: number];
const write = (text: string, [x, y, w, h]: Box, fontSize: number, extra: Partial<LabelElement> = {}): LabelElement => ({
  type: "text", text, x, y, w, h, fontSize, font: "sans", align: "left", bold: true, italic: false, valign: "middle", shrink: true, maxLines: 1, ...extra,
});
const put = (field: string, [x, y, w, h]: Box, fontSize: number, extra: Partial<LabelElement> = {}): LabelElement => ({
  type: "field", field, prefix: "", suffix: "", smallCents: false, x, y, w, h, fontSize, font: "sans", align: "left", bold: true, italic: false, shrink: true, ...extra,
});
const price = (field: string, box: Box, fontSize: number, extra: Partial<LabelElement> = {}): LabelElement =>
  put(field, box, fontSize, { prefix: "R$ ", smallPrefix: true, smallCents: true, align: "center", valign: "middle", ...extra });

export interface ReadyModel {
  name: string;
  /** O que o modelo faz, em uma frase. */
  about: string;
  sheet: LabelSheet;
  elements: LabelElement[];
}

export const MODELS: ReadyModel[] = [
  {
    name: "GÔNDOLA",
    about: "Preço de prateleira com código de barras e preço por comprimido ou ml, na folha A4 de 33 etiquetas.",
    sheet: SHELF,
    elements: [
      put("product.name", [2, 1.5, 59.5, 8], 9, { maxLines: 2 }),
      { type: "barcode", x: 1, y: 10.5, w: 29, h: 13 },
      price("product.price", [31, 9.5, 31, 10], 26, { align: "right" }),
      put("product.unit_price", [31, 20, 31, 3.5], 6.5, { prefix: "R$ ", align: "right", bold: false, maxLines: 1 }),
    ],
  },
  {
    name: "OFERTA DE/POR",
    about: "Preço riscado e preço da oferta em vermelho. Sem desconto cadastrado, sai só o preço normal.",
    sheet: ROLL,
    elements: [
      write("OFERTA", [0, 0, 100, 10], 22, { align: "center", color: "#ffffff", background: RED, showWhen: "discount" }),
      put("product.name", [3, 11, 94, 10], 14, { maxLines: 2 }),
      write("De R$ {preço}", [3, 22, 40, 6], 13, { strike: true, bold: false, showWhen: "discount" }),
      price("discount.price", [3, 28, 58, 18], 50, { color: RED, align: "left", showWhen: "discount" }),
      price("product.price", [3, 24, 58, 22], 50, { align: "left", showWhen: "no_discount" }),
      write("Levando {quantidade} ou mais", [44, 22, 53, 6], 10, { align: "right", showWhen: "quantity" }),
      { type: "barcode", x: 64, y: 30, w: 34, h: 13 },
      write("Válido até {validade}", [3, 46, 58, 3.5], 7, { bold: false, showWhen: "discount" }),
    ],
  },
  {
    name: "LEVE E PAGUE",
    about: "Mostra o total levando a quantidade da promoção. Para produto com leve e pague ou desconto por quantidade.",
    sheet: ROLL,
    elements: [
      { type: "rect", x: 0, y: 0, w: 38, h: 50, stroke: 0, background: YELLOW },
      write("LEVE {quantidade}", [1, 5, 36, 17], 30, { align: "center", showWhen: "quantity" }),
      write("PAGUE {pague}", [1, 25, 36, 17], 30, { align: "center", color: RED, showWhen: "quantity" }),
      put("product.name", [41, 2, 57, 11], 13, { maxLines: 2 }),
      price("discount.total", [41, 13, 57, 18], 48, { showWhen: "quantity" }),
      write("R$ {oferta} cada um, levando {quantidade}", [41, 31, 57, 4], 9, { align: "center", bold: false, showWhen: "quantity" }),
      { type: "barcode", x: 50, y: 36, w: 39, h: 12 },
    ],
  },
  {
    name: "GENÉRICO",
    about: "Tarja amarela de medicamento genérico, com o princípio ativo e o preço. Use só para genéricos.",
    sheet: WIDE,
    elements: [
      write("MEDICAMENTO GENÉRICO", [0, 0, 99, 7], 13, { align: "center", background: YELLOW }),
      put("product.name", [3, 8.5, 93, 10], 13, { maxLines: 2 }),
      put("product.active_ingredient", [3, 19, 48, 4], 8, { bold: false, maxLines: 1 }),
      { type: "barcode", x: 2, y: 24, w: 38, h: 12 },
      price("discount.price", [52, 19, 45, 17], 42, { align: "right", showWhen: "discount" }),
      price("product.price", [52, 19, 45, 17], 42, { align: "right", showWhen: "no_discount" }),
    ],
  },
  {
    name: "CARTAZ A4",
    about: "Um cartaz por folha A4, com a economia em reais e QR Code que abre o WhatsApp da loja.",
    sheet: POSTER,
    elements: [
      write("OFERTA", [10, 10, 190, 48], 130, { align: "center", color: "#ffffff", background: RED, radius: 4, showWhen: "discount" }),
      put("product.name", [10, 66, 190, 48], 54, { align: "center", valign: "middle", maxLines: 3 }),
      write("De R$ {preço} por", [10, 118, 190, 18], 38, { align: "center", bold: false, showWhen: "discount" }),
      price("discount.price", [10, 136, 190, 84], 230, { color: RED, showWhen: "discount" }),
      price("product.price", [10, 128, 190, 92], 230, { showWhen: "no_discount" }),
      write("Você economiza R$ {economia}", [10, 224, 135, 16], 30, { background: YELLOW, align: "center", showWhen: "discount" }),
      write("Levando {quantidade} ou mais", [10, 243, 135, 12], 24, { align: "center", showWhen: "quantity" }),
      write("Oferta válida até {validade}", [10, 258, 135, 9], 16, { bold: false, align: "center", showWhen: "discount" }),
      put("branch.name", [10, 270, 135, 14], 24, { align: "center", valign: "middle", maxLines: 1 }),
      { type: "qr", qrKind: "whatsapp", text: "Olá! Quero saber do produto {descrição}.", x: 152, y: 226, w: 48, h: 48 },
      write("Peça pelo WhatsApp", [148, 275, 56, 9], 14, { align: "center" }),
    ],
  },
];
