/**
 * Etiqueta: tipos, campos, formatos de folha e o desenho do código de barras. Sem nada do
 * navegador nem do servidor: o editor, a prévia e a impressão usam as mesmas contas.
 */

export type ElementType = "text" | "field" | "image" | "barcode" | "line" | "rect" | "qr" | "shape";
export type LabelShape = "ellipse" | "star" | "burst" | "ribbon" | "balloon";
export type LabelFont = "sans" | "serif" | "mono" | "condensed" | "poster" | "black" | "wide" | "script";
export type LabelAlign = "left" | "center" | "right";

/** Posição e tamanho em milímetros, dentro da etiqueta. Tamanho da letra em pontos. */
export interface LabelElement {
  type: ElementType;
  x: number;
  y: number;
  w: number;
  h: number;
  text?: string;
  field?: string;
  prefix?: string;
  suffix?: string;
  fontSize?: number;
  font?: LabelFont;
  align?: LabelAlign;
  bold?: boolean;
  italic?: boolean;
  smallCents?: boolean;
  imageId?: string;
  /** Espessura do traço em mm. No retângulo, 0 é sem contorno. */
  stroke?: number;
  /** Cor da letra ou do traço, como #rrggbb. Sem ela, preto. */
  color?: string;
  /** Cor de fundo do texto ou de preenchimento do retângulo. Sem ela, transparente. */
  background?: string;
  /** Canto arredondado, em mm. */
  radius?: number;
  valign?: "top" | "middle" | "bottom";
  /** Diminui a letra até o texto caber na caixa. */
  shrink?: boolean;
  /** Limite de linhas: o que passa termina em reticências. */
  maxLines?: number;
  /** Riscado, para o preço "de". */
  strike?: boolean;
  /** O texto de antes (o "R$") sai pequeno e no alto. */
  smallPrefix?: boolean;
  /** Giro em graus: x, y, w e h são a área ocupada depois dele. */
  turn?: 90 | 180 | 270;
  /** Inclinação em graus (-45 a 45), em volta do centro. */
  tilt?: number;
  /** O que o QR Code abre: um link (text), o WhatsApp da loja (text é a mensagem) ou um código do produto (field). */
  qrKind?: "link" | "whatsapp" | "field";
  /** Número do WhatsApp do QR Code, só dígitos. Sem ele, o número conectado da filial. */
  phone?: string;
  /** Números embaixo do código de barras. Sem escolha, aparecem a partir de 8 mm de altura. */
  numbers?: "show" | "hide";
  /** Quando o elemento sai: só com desconto, só sem desconto ou só quando é preciso levar mais de um. Sem escolha, sempre. */
  showWhen?: "discount" | "no_discount" | "quantity" | "take_pay";
  shape?: LabelShape;
  /** Traço da linha, do retângulo e da forma. Sem escolha, contínuo. */
  dash?: "dashed" | "dotted";
  underline?: boolean;
  /** Sai em maiúsculas, sem mudar o que foi escrito. */
  upper?: boolean;
  /** Contorno em volta da letra, em mm, e a cor dele (sem cor, branco). */
  outline?: number;
  outlineColor?: string;
  /** Espaço a mais entre as letras, em relação ao tamanho da letra (-0,2 a 1). */
  spacing?: number;
  /** Altura da linha em relação à letra. Sem escolha, LINE_HEIGHT. */
  lineHeight?: number;
  /** Imagem: inteira na caixa (sem escolha), preenchendo e cortando a sobra, ou esticada. */
  fit?: "cover" | "fill";
  /** De 0,1 a 1. Sem ela, sem transparência. */
  opacity?: number;
  /** Nome na lista de camadas. */
  name?: string;
  /** Travado: não se move nem se apaga no editor. */
  locked?: boolean;
  /** Escondido: não aparece no editor nem sai na impressão. */
  hidden?: boolean;
  /** Elementos com o mesmo número são marcados e movidos juntos. */
  group?: number;
}

/** A folha e a etiqueta, em milímetros. */
export interface LabelSheet {
  page_width: number;
  page_height: number;
  margin_top: number;
  margin_left: number;
  columns: number;
  rows: number;
  label_width: number;
  label_height: number;
  gap_x: number;
  gap_y: number;
}

export interface LabelTemplate extends LabelSheet {
  id: string;
  name: string;
  elements: LabelElement[];
  is_active: boolean;
  updated_at: string;
}

export interface LabelImage {
  id: string;
  name: string;
  sha256: string;
}

type FieldKind = "text" | "money" | "percent" | "date" | "number";

/**
 * Campos que a etiqueta mostra (os mesmos de app.label_fields), com o nome, um exemplo para o editor e
 * a palavra que chama o campo no meio de um texto: "Leve {quantidade} por R$ {total}".
 */
export const FIELDS: Record<string, { label: string; kind: FieldKind; sample: string | number; token: string }> = {
  "product.name": { label: "Produto: descrição", kind: "text", sample: "DIPIRONA SODICA 500MG 10 COMPRIMIDOS", token: "descrição" },
  "product.code": { label: "Produto: código", kind: "text", sample: "10234", token: "código" },
  "product.barcode": { label: "Produto: código de barras (número)", kind: "text", sample: "7891234567895", token: "barras" },
  "product.manufacturer": { label: "Produto: fabricante", kind: "text", sample: "LABORATORIO EXEMPLO", token: "fabricante" },
  "product.group": { label: "Produto: agrupamento", kind: "text", sample: "ANALGESICOS", token: "agrupamento" },
  "product.ncm": { label: "Produto: NCM", kind: "text", sample: "30049069", token: "ncm" },
  "product.unit": { label: "Produto: unidade", kind: "text", sample: "CX", token: "unidade" },
  "product.price": { label: "Produto: preço de venda", kind: "money", sample: 12.9, token: "preço" },
  "discount.price": { label: "Desconto: preço com desconto", kind: "money", sample: 8.6, token: "oferta" },
  "discount.percent": { label: "Desconto: percentual", kind: "percent", sample: 33.33, token: "percentual" },
  "discount.min_quantity": { label: "Desconto: quantidade mínima", kind: "number", sample: 3, token: "quantidade" },
  "discount.valid_until": { label: "Desconto: válido até", kind: "date", sample: "2026-12-31", token: "validade" },
  "product.active_ingredient": { label: "Produto: princípio ativo", kind: "text", sample: "DIPIRONA SODICA", token: "princípio" },
  "product.previous_price": { label: "Produto: preço anterior (se baixou nos últimos 30 dias)", kind: "money", sample: 14.5, token: "anterior" },
  "product.unit_price": { label: "Produto: preço por comprimido, ml ou grama", kind: "text", sample: "", token: "preço-unidade" },
  "discount.unit_price": { label: "Desconto: preço por comprimido, ml ou grama", kind: "text", sample: "", token: "oferta-unidade" },
  "discount.savings": { label: "Desconto: economia por unidade", kind: "money", sample: 4.3, token: "economia" },
  "discount.total": { label: "Desconto: total levando a quantidade mínima", kind: "money", sample: 25.8, token: "total" },
  "discount.pay_quantity": { label: "Desconto: pague (no leve e pague)", kind: "number", sample: 2, token: "pague" },
  "branch.name": { label: "Filial: nome", kind: "text", sample: "FARMACIA CENTRO", token: "filial" },
  "print.date": { label: "Data da impressão", kind: "date", sample: "2026-12-29", token: "hoje" },
};

/** Valores de um produto para preencher a etiqueta; o que faltar sai em branco. */
export type LabelData = Record<string, string | number | null | undefined>;

export const SAMPLE_DATA: LabelData = {
  ...Object.fromEntries(Object.entries(FIELDS).map(([key, field]) => [key, field.sample])),
  "branch.whatsapp": "5541999990000",
};

const decimal = (value: number, digits: number) =>
  value.toLocaleString("pt-BR", { minimumFractionDigits: digits, maximumFractionDigits: digits });

/** Valor do campo como sai na etiqueta: preço com duas casas, percentual sem zeros à toa, data em dia/mês/ano. */
export function formatField(field: string, value: string | number | null | undefined): string {
  if (value === null || value === undefined || value === "") return "";
  const kind = FIELDS[field]?.kind ?? "text";
  if (kind === "text") return String(value);
  if (kind === "date") {
    const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(String(value));
    return match ? `${match[3]}/${match[2]}/${match[1]}` : String(value);
  }
  const number = Number(value);
  if (!Number.isFinite(number)) return "";
  if (kind === "money") return decimal(number, 2);
  if (kind === "percent") return `${decimal(number, Number.isInteger(number) ? 0 : Math.round(number * 10) === number * 10 ? 1 : 2)}%`;
  return decimal(number, Number.isInteger(number) ? 0 : 3).replace(/,?0+$/, (zeros) => (zeros.startsWith(",") && /^,0+$/.test(zeros) ? "" : zeros));
}

/** Preço separado em reais e centavos, para os centavos saírem menores: "12,90" vira ["12", ",90"]. */
export function splitMoney(text: string): [string, string] {
  const at = text.lastIndexOf(",");
  return at < 0 ? [text, ""] : [text.slice(0, at), text.slice(at)];
}

const plain = (text: string) => text.normalize("NFD").replace(/[\u0300-\u036f]/g, "").toUpperCase();

const COUNTED: [RegExp, string][] = [
  [/^(COMPRIMIDOS?|COMPR?|CPRS?|CPS?)$/, "comprimido"],
  [/^(CAPSULAS?|CAPS?)$/, "cápsula"],
  [/^(DRAGEAS?|DRG)$/, "drágea"],
  [/^(SACHES?|ENVELOPES?|ENV)$/, "sachê"],
  [/^(UNIDADES?|UNDS?|UN)$/, "unidade"],
];

/**
 * Quanto vem na embalagem, pelo nome do produto: 10 COMPRIMIDOS, 100ML, CREME 30G. Nulo quando não há
 * número ou há mais de um possível: é melhor a etiqueta sair sem o preço por unidade do que com o errado.
 */
export function packageContent(name: string): { amount: number; unit: string } | null {
  const text = plain(name);
  if (/\bKIT\b|\+|\d\s*X\s*\d|\bLEVE\b/.test(text)) return null;
  const counted = [...text.matchAll(/(?<![\d.,])(\d+)\s*([A-Z]+)\b/g)].flatMap((match) => {
    const unit = COUNTED.find(([pattern]) => pattern.test(match[2]));
    return unit ? [{ amount: Number(match[1]), unit: unit[1] }] : [];
  });
  if (counted.length > 0) return counted.length === 1 && counted[0].amount > 1 ? counted[0] : null;
  if (/\b(AMPOLAS?|AMP|FRASCOS|FLACONETES?|SERINGAS|DOSES)\b/.test(text)) return null;
  // "500MG/5ML" é dose; e 1G sozinho também costuma ser: grama só vale para o que se vende por peso.
  const measured = [...text.matchAll(/(?<![\d.,/]\s*)(\d+(?:[.,]\d+)?)\s*(ML|L|G|KG)\b(?!\s*\/)/g)].filter(
    (match) => match[2] === "ML" || match[2] === "L" || /\b(CREME|POMADA|GEL|PASTA|CR|POM|TALCO|SABONETE)\b/.test(text),
  );
  if (measured.length !== 1) return null;
  const big = measured[0][2] === "L" || measured[0][2] === "KG";
  const amount = Number(measured[0][1].replace(",", ".")) * (big ? 1000 : 1);
  return amount > 1 ? { amount, unit: measured[0][2] === "ML" || measured[0][2] === "L" ? "ml" : "grama" } : null;
}

/** Preço por unidade do conteúdo, com a unidade junto: "0,45 por comprimido". Três casas quando dá menos de 10 centavos. */
function unitPrice(price: LabelData[string], data: LabelData): string {
  // No produto vendido por quilo, comprimido ou ml, o preço já é o da unidade.
  if (price == null || price === "" || /^(KG|G|ML|CP|COMP|CAP)$/.test(String(data["product.unit"] ?? ""))) return "";
  const content = packageContent(String(data["product.name"] ?? ""));
  if (!content) return "";
  const value = Number(price) / content.amount;
  return `${decimal(value, value < 0.1 ? 3 : 2)} por ${content.unit}`;
}

/** Valor do campo pronto para a etiqueta. */
export function fieldText(field: string, data: LabelData): string {
  if (field === "product.unit_price") return unitPrice(data["product.price"], data);
  if (field === "discount.unit_price") return unitPrice(data["discount.price"], data);
  return formatField(field, data[field]);
}

const TOKENS = new Map(Object.entries(FIELDS).map(([key, field]) => [plain(field.token), key]));
const TOKEN = /\{([^{}]{1,40})\}/g;
/** Campos chamados no meio do texto. */
export const textFields = (text: string): string[] =>
  [...text.matchAll(TOKEN)].flatMap((match) => TOKENS.get(plain(match[1].trim())) ?? []);

/** Troca cada {campo} pelo valor. Se algum estiver vazio, devolve "": meia frase ("Leve  por ") não pode sair. */
export function fillText(text: string, data: LabelData, encode: (value: string) => string = (value) => value): string {
  let missing = false;
  const filled = text.replace(TOKEN, (whole, name: string) => {
    const field = TOKENS.get(plain(name.trim()));
    if (!field) return whole;
    const value = fieldText(field, data);
    if (value === "") missing = true;
    return encode(value);
  });
  return missing ? "" : filled;
}

/** Número para o link do WhatsApp: com DDD e sem país, ganha o 55. */
export const whatsappPhone = (phone: string): string => (/^\d{10,11}$/.test(phone) ? `55${phone}` : phone);

/** O que vai dentro do QR Code; vazio quando falta o link, o número ou o código do produto. */
export function qrText(element: LabelElement, data: LabelData): string {
  if (element.qrKind === "link") return fillText(element.text ?? "", data, encodeURIComponent);
  if (element.qrKind === "field") return String(data[element.field ?? ""] ?? "");
  const phone = whatsappPhone(element.phone || String(data["branch.whatsapp"] ?? ""));
  if (phone === "") return "";
  // Sem algum valor da mensagem, a conversa abre assim mesmo, sem ela.
  const message = fillText(element.text ?? "", data);
  return `https://wa.me/${phone}${message ? `?text=${encodeURIComponent(message)}` : ""}`;
}

/** O que falta no QR Code para poder gravar, em texto para a tela. */
export function qrProblem(element: LabelElement): string | null {
  if (element.type !== "qr") return null;
  if (element.qrKind === "link" && !/^https?:\/\/\S+$/.test(element.text ?? "")) return "O link do QR Code precisa começar com https:// e não pode ter espaço.";
  if (element.qrKind === "whatsapp" && element.phone && !/^\d{10,13}$/.test(element.phone)) return "O número do WhatsApp do QR Code precisa ter o DDD.";
  return null;
}

/** Se o elemento sai na etiqueta deste produto. */
export function shown(element: LabelElement, data: LabelData): boolean {
  if (element.hidden) return false;
  if (!element.showWhen) return true;
  const discount = data["discount.price"] != null && data["discount.price"] !== "";
  if (element.showWhen === "no_discount") return !discount;
  if (element.showWhen === "take_pay") return discount && Number(data["discount.pay_quantity"] ?? 0) > 0;
  return discount && (element.showWhen === "discount" || Number(data["discount.min_quantity"] ?? 1) > 1);
}

const PRICES = ["product.price", "discount.price", "discount.total"];
/** Campos que o elemento usa, sozinho ou no meio do texto. */
export function elementFields(element: LabelElement): string[] {
  if (element.type === "field" || (element.type === "qr" && element.qrKind === "field")) return element.field ? [element.field] : [];
  return element.type === "text" || element.type === "qr" ? textFields(element.text ?? "") : [];
}

/** O modelo tem preço e nenhum deles sai na etiqueta deste produto. */
export function withoutPrice(elements: LabelElement[], data: LabelData): boolean {
  const priced = elements.filter((element) => element.type !== "qr" && elementFields(element).some((field) => PRICES.includes(field)));
  return priced.length > 0 && !priced.some((element) => shown(element, data) && elementText(element, data) !== "");
}

/** Texto de um elemento de texto ou de campo, já com o que vai antes e depois. */
export function elementText(element: LabelElement, data: LabelData): string {
  if (element.type === "text") return fillText(element.text ?? "", data);
  if (element.type !== "field" || !element.field) return "";
  const value = fieldText(element.field, data);
  return value === "" ? "" : `${element.prefix ?? ""}${value}${element.suffix ?? ""}`;
}

/** Pedaço do texto com o seu tamanho em relação ao da letra do elemento. */
export interface TextPart {
  text: string;
  scale: number;
  raised?: boolean;
}

/** O texto do elemento em pedaços: no preço, o "R$" e os centavos podem sair menores e no alto. */
export function textParts(element: LabelElement, data: LabelData): TextPart[] {
  const parts = splitParts(element, data);
  return element.upper ? parts.map((part) => ({ ...part, text: part.text.toLocaleUpperCase("pt-BR") })) : parts;
}

function splitParts(element: LabelElement, data: LabelData): TextPart[] {
  const text = elementText(element, data);
  if (text === "") return [];
  const money = element.type === "field" && FIELDS[element.field ?? ""]?.kind === "money";
  if (!money || !(element.smallCents || element.smallPrefix)) return [{ text, scale: 1 }];
  const prefix = element.prefix ?? "";
  const suffix = element.suffix ?? "";
  const value = text.slice(prefix.length, text.length - suffix.length);
  const [whole, cents] = element.smallCents ? splitMoney(value) : [value, ""];
  return [
    element.smallPrefix ? { text: prefix, scale: 0.45, raised: true } : { text: prefix, scale: 1 },
    { text: whole, scale: 1 },
    { text: cents, scale: 0.55, raised: true },
    { text: suffix, scale: 1 },
  ].filter((part) => part.text !== "");
}

export const LINE_HEIGHT = 1.1;
/** Folga dos lados do texto com fundo, em mm: a letra não encosta na borda da tarja. */
export const BACKGROUND_PADDING = 0.8;
const MM_PER_PT = 25.4 / 72;

/**
 * Maior letra (de meio em meio ponto, até 3) em que o texto cabe na caixa sem partir palavra.
 * measure devolve a largura do texto com a letra de tamanho 1. singleLine: o preço montado não quebra.
 */
export function fitFontSize(
  parts: TextPart[],
  box: { width: number; height: number; maxLines?: number; singleLine?: boolean; lineHeight?: number },
  fontSize: number,
  measure: (text: string) => number,
): number {
  const words: number[] = [];
  let word: number | null = null;
  for (const part of parts) {
    (box.singleLine ? [part.text] : part.text.split(" ")).forEach((piece, index) => {
      if (index > 0) {
        if (word !== null) words.push(word);
        word = null;
      }
      if (piece !== "") word = (word ?? 0) + measure(piece) * part.scale;
    });
  }
  if (word !== null) words.push(word);
  const space = measure(" ");
  const fits = (size: number) => {
    const letter = size * MM_PER_PT;
    // 1% de folga: o navegador arredonda as larguras para cima.
    const width = box.width / (letter * 1.01);
    let lines = 1;
    let used = 0;
    for (const length of words) {
      if (length > width) return false;
      if (used === 0) used = length;
      else if (used + space + length <= width) used += space + length;
      else {
        lines += 1;
        used = length;
      }
    }
    return lines <= (box.maxLines ?? Infinity) && lines * letter * (box.lineHeight ?? LINE_HEIGHT) <= box.height + 0.01;
  };
  let size = fontSize;
  while (size > 3 && !fits(size)) size = Math.max(3, Math.ceil(size * 2 - 1) / 2);
  return size;
}

const round = (value: number) => Math.round(value * 100) / 100;

/** Contorno da forma, em mm, ocupando a caixa inteira. O traço fica por dentro, para não ser cortado. */
export function shapePath(shape: LabelShape, width: number, height: number, stroke = 0): string {
  const inset = Math.min(stroke, width, height) / 2;
  const w = width - 2 * inset;
  const h = height - 2 * inset;
  const at = (x: number, y: number) => `${round(inset + x * w)} ${round(inset + y * h)}`;
  if (shape === "ellipse") {
    const arc = `A${round(w / 2)} ${round(h / 2)} 0 1 1`;
    return `M${at(0, 0.5)}${arc} ${at(1, 0.5)}${arc} ${at(0, 0.5)}Z`;
  }
  if (shape === "star" || shape === "burst") {
    const tips = shape === "star" ? 5 : 16;
    const inner = shape === "star" ? 0.42 : 0.82;
    const points = Array.from({ length: tips * 2 }, (_, index) => {
      const angle = (index * Math.PI) / tips - Math.PI / 2;
      const radius = index % 2 === 0 ? 1 : inner;
      return [Math.cos(angle) * radius, Math.sin(angle) * radius];
    });
    // A estrela não encosta embaixo nem dos lados do círculo dela: estica até a caixa.
    const [xs, ys] = [points.map(([x]) => x), points.map(([, y]) => y)];
    const [left, top] = [Math.min(...xs), Math.min(...ys)];
    const [wide, tall] = [Math.max(...xs) - left, Math.max(...ys) - top];
    return `M${points.map(([x, y]) => at((x - left) / wide, (y - top) / tall)).join("L")}Z`;
  }
  if (shape === "ribbon") {
    const notch = Math.min(h / 2, w / 4) / w;
    return `M${[at(0, 0), at(1, 0), at(1 - notch, 0.5), at(1, 1), at(0, 1), at(notch, 0.5)].join("L")}Z`;
  }
  // Balão: caixa de cantos redondos e a ponta embaixo, à esquerda.
  const corner = Math.min(w, h) * 0.18;
  const [rx, ry] = [corner / w, corner / h];
  const base = 0.78;
  const curve = `A${round(corner)} ${round(corner)} 0 0 1 `;
  return (
    `M${at(rx, 0)}L${at(1 - rx, 0)}${curve}${at(1, ry)}L${at(1, base - ry)}${curve}${at(1 - rx, base)}L${at(0.45, base)}L${at(0.2, 1)}` +
    `L${at(0.25, base)}L${at(rx, base)}${curve}${at(0, base - ry)}L${at(0, ry)}${curve}${at(rx, 0)}Z`
  );
}

/** Formatos prontos, como ponto de partida. As medidas de cada marca de folha mudam: confira com a régua. */
export const PRESETS: { name: string; sheet: LabelSheet }[] = [
  { name: "A4 · 3 colunas × 11 linhas (63,5 × 25,4 mm)", sheet: { page_width: 210, page_height: 297, margin_top: 8.8, margin_left: 7.2, columns: 3, rows: 11, label_width: 63.5, label_height: 25.4, gap_x: 2.5, gap_y: 0 } },
  { name: "A4 · 3 colunas × 7 linhas (63,5 × 38,1 mm)", sheet: { page_width: 210, page_height: 297, margin_top: 15.1, margin_left: 7.2, columns: 3, rows: 7, label_width: 63.5, label_height: 38.1, gap_x: 2.5, gap_y: 0 } },
  { name: "A4 · 2 colunas × 7 linhas (99 × 38,1 mm)", sheet: { page_width: 210, page_height: 297, margin_top: 15.1, margin_left: 4.7, columns: 2, rows: 7, label_width: 99, label_height: 38.1, gap_x: 2.6, gap_y: 0 } },
  { name: "A4 · 5 colunas × 13 linhas (38 × 21 mm)", sheet: { page_width: 210, page_height: 297, margin_top: 12, margin_left: 10, columns: 5, rows: 13, label_width: 38, label_height: 21, gap_x: 0, gap_y: 0 } },
  { name: "Carta · 3 colunas × 10 linhas (66,7 × 25,4 mm)", sheet: { page_width: 215.9, page_height: 279.4, margin_top: 12.7, margin_left: 4.8, columns: 3, rows: 10, label_width: 66.7, label_height: 25.4, gap_x: 3.1, gap_y: 0 } },
  { name: "Rolo térmico · 1 coluna (50 × 30 mm)", sheet: { page_width: 50, page_height: 30, margin_top: 0, margin_left: 0, columns: 1, rows: 1, label_width: 50, label_height: 30, gap_x: 0, gap_y: 0 } },
  { name: "Rolo térmico · 1 coluna (100 × 50 mm)", sheet: { page_width: 100, page_height: 50, margin_top: 0, margin_left: 0, columns: 1, rows: 1, label_width: 100, label_height: 50, gap_x: 0, gap_y: 0 } },
  { name: "Rolo térmico · 2 colunas (40 × 25 mm)", sheet: { page_width: 84, page_height: 25, margin_top: 0, margin_left: 1, columns: 2, rows: 1, label_width: 40, label_height: 25, gap_x: 2, gap_y: 0 } },
  { name: "Rolo térmico · 3 colunas (33 × 22 mm)", sheet: { page_width: 105, page_height: 22, margin_top: 0, margin_left: 1, columns: 3, rows: 1, label_width: 33, label_height: 22, gap_x: 2, gap_y: 0 } },
];

/** O que falta para as etiquetas caberem na folha, em texto para a tela; nulo quando cabem. */
export function sheetProblem(sheet: LabelSheet): string | null {
  const width = sheet.margin_left + sheet.columns * sheet.label_width + (sheet.columns - 1) * sheet.gap_x;
  const height = sheet.margin_top + sheet.rows * sheet.label_height + (sheet.rows - 1) * sheet.gap_y;
  if (width > sheet.page_width + 0.5) return `As colunas ocupam ${decimal(width, 1)} mm e a folha tem ${decimal(sheet.page_width, 1)} mm de largura.`;
  if (height > sheet.page_height + 0.5) return `As linhas ocupam ${decimal(height, 1)} mm e a folha tem ${decimal(sheet.page_height, 1)} mm de altura.`;
  return null;
}

/** Canto de cada etiqueta na folha, em mm, da esquerda para a direita e de cima para baixo. */
export function labelPositions(sheet: LabelSheet): { left: number; top: number }[] {
  const positions: { left: number; top: number }[] = [];
  for (let row = 0; row < sheet.rows; row += 1) {
    for (let column = 0; column < sheet.columns; column += 1) {
      positions.push({
        left: sheet.margin_left + column * (sheet.label_width + sheet.gap_x),
        top: sheet.margin_top + row * (sheet.label_height + sheet.gap_y),
      });
    }
  }
  return positions;
}

/** Produto puxado para a emissão: os valores dos campos (data) e o que a lista mostra. */
export interface LabelProduct {
  product_id: string;
  code: number | string;
  name: string;
  barcode: string | null;
  changed_at: string | null;
  scheduled_for: string | null;
  invoice_quantity: number | null;
  current_price: number | null;
  discount_name: string | null;
  data: LabelData;
}

/** Limites da emissão, os mesmos do banco (app.record_label_print). */
export const MAX_LABELS_PER_PRODUCT = 999;
export const MAX_LABELS = 20000;

/** Quantidade de etiquetas digitada: inteiro de 1 a 999; o que não for número vira 1. */
export function labelQuantity(value: unknown): number {
  const number = Math.floor(Number(value));
  if (!Number.isFinite(number) || number < 1) return 1;
  return Math.min(number, MAX_LABELS_PER_PRODUCT);
}

/**
 * Distribui as etiquetas nas folhas: cada produto repetido pela quantidade, pulando as primeiras
 * posições da primeira folha (startAt, a partir de 1) para aproveitar uma folha já usada.
 * Cada folha é a lista das posições, com nulo onde não sai etiqueta.
 */
export function labelPages<T>(items: { data: T; quantity: number }[], perPage: number, startAt = 1): (T | null)[][] {
  const size = Math.max(1, Math.floor(perPage));
  const skip = Math.min(Math.max(Math.floor(startAt) - 1, 0), size - 1);
  const cells: (T | null)[] = Array.from({ length: skip }, () => null);
  for (const item of items) {
    for (let i = 0; i < item.quantity; i += 1) cells.push(item.data);
  }
  if (cells.length === skip) return [];
  const pages: (T | null)[][] = [];
  for (let at = 0; at < cells.length; at += size) pages.push(cells.slice(at, at + size));
  return pages;
}

// ---------------------------------------------------------------------------------------------
// Código de barras. EAN-13 e EAN-8 quando o número é um GTIN válido; senão, Code 128 (conjunto B).
// O resultado é a sequência de módulos: "1" é barra, "0" é espaço.

const EAN_L = ["0001101", "0011001", "0010011", "0111101", "0100011", "0110001", "0101111", "0111011", "0110111", "0001011"];
const EAN_PARITY = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG", "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"];
const invert = (bits: string) => bits.replace(/[01]/g, (bit) => (bit === "0" ? "1" : "0"));
const eanR = (digit: number) => invert(EAN_L[digit]);
const eanG = (digit: number) => eanR(digit).split("").reverse().join("");

/** Dígito verificador do GTIN (EAN-8, EAN-13) confere. */
export function isGtin(code: string): boolean {
  if (!/^(\d{8}|\d{13})$/.test(code)) return false;
  const digits = code.split("").map(Number);
  const check = digits.pop() as number;
  const sum = digits.reverse().reduce((total, digit, index) => total + digit * (index % 2 === 0 ? 3 : 1), 0);
  return (10 - (sum % 10)) % 10 === check;
}

function ean(code: string): string {
  const digits = code.split("").map(Number);
  if (digits.length === 8) {
    return `101${digits.slice(0, 4).map((d) => EAN_L[d]).join("")}01010${digits.slice(4).map(eanR).join("")}101`;
  }
  const parity = EAN_PARITY[digits[0]];
  const left = digits.slice(1, 7).map((d, index) => (parity[index] === "L" ? EAN_L[d] : eanG(d))).join("");
  return `101${left}01010${digits.slice(7).map(eanR).join("")}101`;
}

// Larguras de barra e espaço de cada símbolo do Code 128 (valores 0 a 105) e a parada.
const CODE128 =
  "212222 222122 222221 121223 121322 131222 122213 122312 132212 221213 221312 231212 112232 122132 122231 113222 123122 123221 223211 221132 221231 213212 223112 312131 311222 321122 321221 312212 322112 322211 212123 212321 232121 111323 131123 131321 112313 132113 132311 211313 231113 231311 112133 112331 132131 113123 113321 133121 313121 211331 231131 213113 213311 213131 311123 311321 331121 312113 312311 332111 314111 221411 431111 111224 111422 121124 121421 141122 141221 112214 112412 122114 122411 142112 142211 241211 221114 413111 241112 134111 111242 121142 121241 114212 124112 124211 411212 421112 421211 212141 214121 412121 111143 111341 131141 114113 114311 411113 411311 113141 114131 311141 411131 211412 211214 211232".split(" ");
const CODE128_STOP = "2331112";
const widthsToBits = (widths: string) =>
  widths.split("").map((width, index) => (index % 2 === 0 ? "1" : "0").repeat(Number(width))).join("");

/** Valores dos símbolos do Code 128 B para um texto ASCII imprimível, com início e verificador. */
export function code128Values(text: string): number[] {
  const values = [104, ...text.split("").map((char) => char.charCodeAt(0) - 32)];
  const check = values.reduce((total, value, index) => total + value * Math.max(index, 1), 0) % 103;
  return [...values, check];
}

export interface Barcode {
  kind: "ean" | "code128";
  /** Módulos: "1" barra, "0" espaço. */
  bits: string;
  text: string;
}

/** Código de barras do texto; nulo quando não dá para desenhar (vazio, longo demais ou com caractere fora do ASCII). */
export function barcode(code: string | number | null | undefined): Barcode | null {
  const text = String(code ?? "").trim();
  if (text === "") return null;
  if (isGtin(text)) return { kind: "ean", bits: ean(text), text };
  if (text.length > 30 || !/^[\x20-\x7e]+$/.test(text)) return null;
  const bits = code128Values(text).map((value) => widthsToBits(CODE128[value])).join("") + widthsToBits(CODE128_STOP);
  return { kind: "code128", bits, text };
}

/** Barras como retângulos (início e largura em módulos), para desenhar em SVG. */
export function barcodeBars(bits: string): { x: number; width: number }[] {
  const bars: { x: number; width: number }[] = [];
  for (let index = 0; index < bits.length; index += 1) {
    if (bits[index] !== "1") continue;
    const last = bars.at(-1);
    if (last && last.x + last.width === index) last.width += 1;
    else bars.push({ x: index, width: 1 });
  }
  return bars;
}
