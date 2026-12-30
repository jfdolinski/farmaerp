"use client";

import QRCode from "qrcode";
import { useSyncExternalStore } from "react";
import {
  BACKGROUND_PADDING,
  barcode,
  barcodeBars,
  fitFontSize,
  LINE_HEIGHT,
  qrText,
  shapePath,
  shown,
  textParts,
  type LabelData,
  type LabelElement,
} from "./label";

const FONTS: Record<string, string> = {
  sans: "Arial, Helvetica, sans-serif",
  serif: "Georgia, 'Times New Roman', serif",
  mono: "'Courier New', Courier, monospace",
  condensed: "'Arial Narrow', 'Roboto Condensed', Arial, sans-serif",
  poster: "Impact, Haettenschweiler, 'Arial Narrow', sans-serif",
  black: "'Arial Black', Arial, sans-serif",
  wide: "Verdana, Geneva, sans-serif",
  script: "'Segoe Script', 'Brush Script MT', cursive",
};
const mm = (value: number) => `${value}mm`;

const widths = new Map<string, number>();
let context: CanvasRenderingContext2D | null = null;

/** Largura do texto com letra de tamanho 1. Guarda o resultado: as mesmas palavras se repetem na folha. */
function measure(font: string, text: string): number {
  const key = `${font}|${text}`;
  let width = widths.get(key);
  if (width === undefined) {
    context ??= document.createElement("canvas").getContext("2d");
    if (!context) return text.length * 0.6;
    context.font = font;
    width = context.measureText(text).width / 100;
    if (widths.size > 20000) widths.clear();
    widths.set(key, width);
  }
  return width;
}

const noChange = () => () => undefined;
/** Falso só no desenho feito no servidor, que não tem como medir a letra. */
const useBrowser = () => useSyncExternalStore(noChange, () => true, () => false);

/** Quanto subir o pedaço menor (em relação à letra dele) para o alto dele ficar na altura do alto dos números. */
const DIGIT_HEIGHT = 0.716;
const raise = (scale: number) => (DIGIT_HEIGHT * (1 - scale)) / scale;

const VERTICAL = { top: "flex-start", middle: "center", bottom: "flex-end" } as const;

function Words({ element, data }: { element: LabelElement; data: LabelData }) {
  const browser = useBrowser();
  const parts = textParts(element, data);
  if (parts.length === 0) return null;
  const family = FONTS[element.font ?? "sans"];
  const padding = element.background ? BACKGROUND_PADDING : 0;
  const singleLine = Boolean(element.smallPrefix);
  const letterSpacing = element.spacing ? `${element.spacing}em` : undefined;
  let fontSize = element.fontSize ?? 10;
  if (element.shrink && browser) {
    const font = `${element.italic ? "italic" : "normal"} ${element.bold ? 700 : 400} 100px ${family}`;
    fontSize = fitFontSize(
      parts,
      { width: Math.max(element.w - 2 * padding, 0.1), height: element.h, maxLines: element.maxLines, singleLine, lineHeight: element.lineHeight },
      fontSize,
      (text) => measure(font, text) + text.length * (element.spacing ?? 0),
    );
  }
  return (
    <div
      style={{
        width: "100%",
        height: "100%",
        boxSizing: "border-box",
        overflow: "hidden",
        display: "flex",
        flexDirection: "column",
        justifyContent: VERTICAL[element.valign ?? "top"],
        padding: `0 ${mm(padding)}`,
        background: element.background,
        borderRadius: element.radius ? mm(element.radius) : undefined,
      }}
    >
      {/* O limite de linhas fica numa caixa de dentro: direto no filho da caixa flexível ele não funciona. */}
      <div style={{ minHeight: 0, flexShrink: 0 }}>
        <div
          style={{
            fontFamily: family,
            fontSize: `${fontSize}pt`,
            fontWeight: element.bold ? 700 : 400,
            fontStyle: element.italic ? "italic" : "normal",
            textAlign: element.align ?? "left",
            textDecoration: [element.underline && "underline", element.strike && "line-through"].filter(Boolean).join(" ") || undefined,
            lineHeight: element.lineHeight ?? LINE_HEIGHT,
            letterSpacing,
            // O contorno é desenhado antes da letra e metade dele fica embaixo dela: por isso o dobro.
            ...(element.outline
              ? { WebkitTextStroke: `${mm(element.outline * 2)} ${element.outlineColor ?? "#fff"}`, paintOrder: "stroke fill" }
              : null),
            overflowWrap: "anywhere",
            whiteSpace: singleLine ? "nowrap" : undefined,
            color: element.color ?? "#000",
            ...(element.maxLines
              ? { display: "-webkit-box", WebkitBoxOrient: "vertical" as const, WebkitLineClamp: element.maxLines, overflow: "hidden" }
              : null),
          }}
        >
          {parts.map((part, index) =>
            !part.raised ? (
              part.text
            ) : (
              <span key={index} style={{ fontSize: `${part.scale * 100}%`, verticalAlign: `${raise(part.scale)}em`, whiteSpace: "pre", letterSpacing }}>
                {part.text}
              </span>
            ),
          )}
        </div>
      </div>
    </div>
  );
}

function Bars({ element, data }: { element: LabelElement; data: LabelData }) {
  const code = barcode(data["product.barcode"]);
  if (!code) return null;
  // Margem clara de 10 módulos de cada lado, como o leitor precisa. Os números só cabem a partir de 8 mm.
  const quiet = 10;
  const withText = element.numbers ? element.numbers === "show" : element.h >= 8;
  return (
    <div style={{ display: "flex", flexDirection: "column", width: "100%", height: "100%" }}>
      <svg
        viewBox={`0 0 ${code.bits.length + 2 * quiet} 10`}
        preserveAspectRatio="none"
        style={{ flex: 1, minHeight: 0, width: "100%", display: "block" }}
        role="img"
        aria-label={`Código de barras ${code.text}`}
      >
        {barcodeBars(code.bits).map((bar) => (
          <rect key={bar.x} x={bar.x + quiet} y={0} width={bar.width} height={10} fill="#000" />
        ))}
      </svg>
      {withText && (
        <div style={{ fontFamily: FONTS.mono, fontSize: `${element.fontSize ?? 7}pt`, lineHeight: 1, textAlign: "center", letterSpacing: "0.08em" }}>
          {code.text}
        </div>
      )}
    </div>
  );
}

const drawings = new Map<string, { size: number; path: string } | null>();

/** Desenho do QR Code, feito na hora: na impressão não dá para esperar imagem carregar. */
export function qrDrawing(text: string): { size: number; path: string } | null {
  let drawing = drawings.get(text);
  if (drawing === undefined) {
    try {
      const { modules } = QRCode.create(text, { errorCorrectionLevel: "M" });
      let path = "";
      for (let row = 0; row < modules.size; row += 1) {
        for (let column = 0; column < modules.size; column += 1) {
          if (!modules.get(row, column)) continue;
          let width = 1;
          while (column + width < modules.size && modules.get(row, column + width)) width += 1;
          path += `M${column} ${row}h${width}v1h-${width}z`;
          column += width;
        }
      }
      drawing = { size: modules.size, path };
    } catch {
      // Texto grande demais para um QR Code.
      drawing = null;
    }
    if (drawings.size > 5000) drawings.clear();
    drawings.set(text, drawing);
  }
  return drawing;
}

/** Margem clara em volta do QR Code, em quadrinhos, como o leitor precisa. */
export const QR_QUIET = 4;

function Qr({ element, data }: { element: LabelElement; data: LabelData }) {
  const text = qrText(element, data);
  const drawing = text === "" ? null : qrDrawing(text);
  if (!drawing) return null;
  const side = drawing.size + 2 * QR_QUIET;
  return (
    <svg viewBox={`${-QR_QUIET} ${-QR_QUIET} ${side} ${side}`} style={{ width: "100%", height: "100%", display: "block" }} shapeRendering="crispEdges" role="img" aria-label="QR Code">
      <rect x={-QR_QUIET} y={-QR_QUIET} width={side} height={side} fill="#fff" />
      <path d={drawing.path} fill="#000" />
    </svg>
  );
}

function Content({ element, data }: { element: LabelElement; data: LabelData }) {
  if (element.type === "barcode") return <Bars element={element} data={data} />;
  if (element.type === "qr") return <Qr element={element} data={data} />;
  if (element.type === "image") {
    return element.imageId ? (
      // eslint-disable-next-line @next/next/no-img-element -- imagem do próprio grupo, impressa no tamanho da etiqueta
      <img src={`/etiquetas/imagem/${element.imageId}`} alt="" style={{ width: "100%", height: "100%", objectFit: element.fit ?? "contain", display: "block" }} />
    ) : null;
  }
  if (element.type === "rect") {
    const stroke = element.stroke ?? 0.3;
    return (
      <div
        style={{
          width: "100%",
          height: "100%",
          boxSizing: "border-box",
          border: stroke > 0 ? `${mm(stroke)} ${element.dash ?? "solid"} ${element.color ?? "#000"}` : undefined,
          background: element.background,
          borderRadius: element.radius ? mm(element.radius) : undefined,
        }}
      />
    );
  }
  if (element.type === "line") {
    const horizontal = element.w >= element.h;
    if (element.dash) {
      const line = `${mm(element.stroke ?? 0.3)} ${element.dash} ${element.color ?? "#000"}`;
      return <div style={horizontal ? { width: "100%", borderTop: line } : { height: "100%", width: 0, borderLeft: line }} />;
    }
    return (
      <div
        style={{
          width: horizontal ? "100%" : mm(element.stroke ?? 0.3),
          height: horizontal ? mm(element.stroke ?? 0.3) : "100%",
          background: element.color ?? "#000",
        }}
      />
    );
  }
  if (element.type === "shape") {
    const stroke = element.stroke ?? 0.3;
    return (
      <svg viewBox={`0 0 ${element.w} ${element.h}`} preserveAspectRatio="none" style={{ width: "100%", height: "100%", display: "block" }} aria-hidden="true">
        <path
          d={shapePath(element.shape ?? "ellipse", element.w, element.h, stroke)}
          fill={element.background ?? "none"}
          stroke={stroke > 0 ? (element.color ?? "#000") : "none"}
          strokeWidth={stroke}
          strokeLinejoin="round"
          strokeLinecap={element.dash === "dotted" ? "round" : undefined}
          strokeDasharray={element.dash === "dotted" ? `0 ${stroke * 2}` : element.dash ? `${stroke * 3} ${stroke * 2}` : undefined}
        />
      </svg>
    );
  }
  return <Words element={element} data={data} />;
}

/** O conteúdo já girado: a área do elemento é a ocupada depois do giro, então de lado troca largura por altura. */
function Turned({ element, data }: { element: LabelElement; data: LabelData }) {
  if (!element.turn) return <Content element={element} data={data} />;
  const sideways = element.turn !== 180;
  const w = sideways ? element.h : element.w;
  const h = sideways ? element.w : element.h;
  return (
    <div
      style={{
        position: "absolute",
        left: mm((element.w - w) / 2),
        top: mm((element.h - h) / 2),
        width: mm(w),
        height: mm(h),
        transform: `rotate(${element.turn}deg)`,
      }}
    >
      <Content element={{ ...element, w, h }} data={data} />
    </div>
  );
}

/** Uma etiqueta no tamanho real (em milímetros), preenchida com os valores de um produto. */
export function LabelView({
  width,
  height,
  elements,
  data,
  showAll,
}: {
  width: number;
  height: number;
  elements: LabelElement[];
  data: LabelData;
  /** No editor: mostra também o que não sairia com estes dados, apagado, menos os destes índices (os marcados). */
  showAll?: number[];
}) {
  return (
    <div
      style={{
        position: "relative",
        width: mm(width),
        height: mm(height),
        overflow: "hidden",
        background: "#fff",
        // O papel é branco também para quem usa o tema escuro.
        color: "#000",
        // Sem isto o navegador imprime sem os fundos, e a letra branca some no papel.
        printColorAdjust: "exact",
        WebkitPrintColorAdjust: "exact",
      }}
    >
      {elements.map((element, index) => !element.hidden && (showAll !== undefined || shown(element, data)) && (
        <div
          key={index}
          style={{
            position: "absolute",
            left: mm(element.x),
            top: mm(element.y),
            width: mm(element.w),
            height: mm(element.h),
            opacity: showAll && !showAll.includes(index) && !shown(element, data) ? 0.15 : element.opacity,
            transform: element.tilt ? `rotate(${element.tilt}deg)` : undefined,
          }}
        >
          <Turned element={element} data={data} />
        </div>
      ))}
    </div>
  );
}
