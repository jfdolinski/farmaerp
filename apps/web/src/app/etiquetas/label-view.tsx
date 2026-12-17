import { barcode, barcodeBars, elementText, FIELDS, splitMoney, type LabelData, type LabelElement } from "./label";

const FONTS: Record<string, string> = {
  sans: "Arial, Helvetica, sans-serif",
  serif: "Georgia, 'Times New Roman', serif",
  mono: "'Courier New', Courier, monospace",
  condensed: "'Arial Narrow', 'Roboto Condensed', Arial, sans-serif",
};
const mm = (value: number) => `${value}mm`;

function Bars({ element, data }: { element: LabelElement; data: LabelData }) {
  const code = barcode(data["product.barcode"]);
  if (!code) return null;
  // Margem clara de 10 módulos de cada lado, como o leitor precisa. Os números só cabem a partir de 8 mm.
  const quiet = 10;
  const withText = element.h >= 8;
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
        <div style={{ fontFamily: FONTS.mono, fontSize: "7pt", lineHeight: 1, textAlign: "center", letterSpacing: "0.08em" }}>
          {code.text}
        </div>
      )}
    </div>
  );
}

function Content({ element, data }: { element: LabelElement; data: LabelData }) {
  if (element.type === "barcode") return <Bars element={element} data={data} />;
  if (element.type === "image") {
    return element.imageId ? (
      // eslint-disable-next-line @next/next/no-img-element -- imagem do próprio grupo, impressa no tamanho da etiqueta
      <img src={`/etiquetas/imagem/${element.imageId}`} alt="" style={{ width: "100%", height: "100%", objectFit: "contain", display: "block" }} />
    ) : null;
  }
  if (element.type === "rect") {
    return <div style={{ width: "100%", height: "100%", boxSizing: "border-box", border: `${mm(element.stroke ?? 0.3)} solid #000` }} />;
  }
  if (element.type === "line") {
    const horizontal = element.w >= element.h;
    return (
      <div
        style={{
          width: horizontal ? "100%" : mm(element.stroke ?? 0.3),
          height: horizontal ? mm(element.stroke ?? 0.3) : "100%",
          background: "#000",
        }}
      />
    );
  }
  const text = elementText(element, data);
  const money = element.type === "field" && element.smallCents && FIELDS[element.field ?? ""]?.kind === "money";
  const style = {
    width: "100%",
    height: "100%",
    overflow: "hidden",
    fontFamily: FONTS[element.font ?? "sans"],
    fontSize: `${element.fontSize ?? 10}pt`,
    fontWeight: element.bold ? 700 : 400,
    fontStyle: element.italic ? "italic" : "normal",
    textAlign: element.align ?? "left",
    lineHeight: 1.1,
    overflowWrap: "anywhere",
    color: "#000",
  } as const;
  if (money && text !== "") {
    const value = text.slice((element.prefix ?? "").length, text.length - (element.suffix ?? "").length);
    const [whole, cents] = splitMoney(value);
    return (
      <div style={style}>
        {element.prefix}
        {whole}
        <span style={{ fontSize: "55%", verticalAlign: "top" }}>{cents}</span>
        {element.suffix}
      </div>
    );
  }
  return <div style={style}>{text}</div>;
}

/** Uma etiqueta no tamanho real (em milímetros), preenchida com os valores de um produto. */
export function LabelView({
  width,
  height,
  elements,
  data,
}: {
  width: number;
  height: number;
  elements: LabelElement[];
  data: LabelData;
}) {
  return (
    <div style={{ position: "relative", width: mm(width), height: mm(height), overflow: "hidden", background: "#fff" }}>
      {elements.map((element, index) => (
        <div
          key={index}
          style={{ position: "absolute", left: mm(element.x), top: mm(element.y), width: mm(element.w), height: mm(element.h) }}
        >
          <Content element={element} data={data} />
        </div>
      ))}
    </div>
  );
}
