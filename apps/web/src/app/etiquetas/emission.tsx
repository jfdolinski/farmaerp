"use client";

import { useEffect, useMemo, useState, useTransition } from "react";
import { createPortal } from "react-dom";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { listInvoices, pullProducts, recordPrint, type LabelInvoice, type ProductFilter } from "./actions";
import look from "./etiquetas.module.css";
import {
  elementFields,
  formatField,
  labelPages,
  labelPositions,
  labelQuantity,
  MAX_LABELS,
  type LabelData,
  type LabelProduct,
  type LabelTemplate,
  qrText,
  withoutPrice,
} from "./label";
import { LabelView } from "./label-view";

type Source = ProductFilter["source"];
interface Row extends LabelProduct {
  quantity: number;
}

const SOURCES: { value: Source; label: string; hint: string }[] = [
  { value: "search", label: "Avulso", hint: "Digite o nome, o código ou leia o código de barras do produto." },
  { value: "price_changed", label: "Preços alterados", hint: "Produtos com preço de venda alterado desde a data escolhida." },
  { value: "discount", label: "Descontos cadastrados", hint: "Produtos com desconto, promoção, leve X pague Y ou desconto por quantidade." },
  { value: "scheduled", label: "Preços agendados", hint: "Produtos com preço agendado na conferência de preços da nota. A etiqueta já sai com o preço novo." },
  { value: "invoice", label: "Nota de entrada", hint: "Produtos de uma nota de entrada lançada nos últimos 60 dias." },
];
const PX_PER_MM = 96 / 25.4;
const PRINT_ROOT = "label-print-root";
const brDate = (value: string) => {
  const match = /^(\d{4})-(\d{2})-(\d{2})/.exec(value);
  return match ? `${match[3]}/${match[2]}/${match[1]}` : value;
};
const dateTime = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", day: "2-digit", month: "2-digit", hour: "2-digit", minute: "2-digit" });
/** Dia de hoje em Brasília, deslocado, no formato dos campos de data. */
const day = (offset = 0) => new Date(Date.now() - 3 * 3600_000 + offset * 86400_000).toISOString().slice(0, 10);
const money = (value: unknown) => formatField("product.price", value as number | null);

/** Uma folha no tamanho real, com as etiquetas nas posições do modelo. */
function Sheet({ template, cells, outline }: { template: LabelTemplate; cells: (LabelData | null)[]; outline?: boolean }) {
  const positions = labelPositions(template);
  return (
    <div style={{ position: "relative", width: `${template.page_width}mm`, height: `${template.page_height}mm`, overflow: "hidden", background: "#fff" }}>
      {cells.map((data, index) =>
        data || outline ? (
          <div
            key={index}
            style={{
              position: "absolute",
              left: `${positions[index].left}mm`,
              top: `${positions[index].top}mm`,
              outline: outline ? "1px dashed rgb(0 0 0 / 25%)" : undefined,
              width: `${template.label_width}mm`,
              height: `${template.label_height}mm`,
            }}
          >
            {data && <LabelView width={template.label_width} height={template.label_height} elements={template.elements} data={data} />}
          </div>
        ) : null,
      )}
    </div>
  );
}

/** Emissão: puxa os produtos por um filtro, ajusta as quantidades, escolhe o modelo e imprime pelo navegador. */
export function Emission({ templates, branches }: { templates: LabelTemplate[]; branches: { id: string; name: string }[] }) {
  const active = useMemo(() => templates.filter((template) => template.is_active), [templates]);
  const [branchId, setBranchId] = useState(branches[0]?.id ?? "");
  const [source, setSource] = useState<Source>("search");
  const [query, setQuery] = useState("");
  const [since, setSince] = useState(() => day(-7));
  const [mode, setMode] = useState<"current" | "starting">("current");
  const [from, setFrom] = useState(() => day(0));
  const [to, setTo] = useState(() => day(7));
  const [invoices, setInvoices] = useState<LabelInvoice[] | null>(null);
  const [invoiceId, setInvoiceId] = useState("");
  const [useInvoiceQuantity, setUseInvoiceQuantity] = useState(true);
  const [candidates, setCandidates] = useState<LabelProduct[]>([]);
  const [rows, setRows] = useState<Row[]>([]);
  const [templateId, setTemplateId] = useState(active[0]?.id ?? "");
  const [startAt, setStartAt] = useState(1);
  const [notice, setNotice] = useState("");
  const [error, setError] = useState<ApiError | undefined>();
  const [printing, setPrinting] = useState(false);
  const [pending, startTransition] = useTransition();

  const template = active.find((item) => item.id === templateId) ?? null;
  const perPage = template ? template.columns * template.rows : 1;
  const total = rows.reduce((sum, row) => sum + row.quantity, 0);
  const pages = useMemo(
    () => (template ? labelPages(rows, template.columns * template.rows, startAt) : []),
    [rows, template, startAt],
  );
  const usesDiscount = template?.elements.some((element) => !element.showWhen && elementFields(element).some((field) => field.startsWith("discount."))) ?? false;
  const priceless = template ? rows.filter((row) => withoutPrice(template.elements, row.data)).length : 0;
  const withoutPhone = template !== null && rows.length > 0 && template.elements.some((element) => element.type === "qr" && element.qrKind === "whatsapp" && qrText(element, rows[0].data) === "");
  const withoutDiscount = rows.filter((row) => row.data["discount.price"] == null).length;

  // A impressão monta todas as folhas só na hora, fora da tela, e chama o navegador.
  useEffect(() => {
    if (!printing) return;
    const done = () => setPrinting(false);
    window.addEventListener("afterprint", done);
    const timer = window.setTimeout(() => window.print(), 150);
    return () => {
      window.clearTimeout(timer);
      window.removeEventListener("afterprint", done);
    };
  }, [printing]);

  function add(items: LabelProduct[], quantityOf: (item: LabelProduct) => number = () => 1) {
    setRows((current) => {
      const known = new Map(current.map((row) => [row.product_id, row]));
      const next = [...current];
      for (const item of items) {
        const existing = known.get(item.product_id);
        if (existing) {
          // Puxado de novo: os valores são atualizados e a quantidade que a pessoa ajustou fica.
          next[next.indexOf(existing)] = { ...item, quantity: existing.quantity };
        } else {
          next.push({ ...item, quantity: labelQuantity(quantityOf(item)) });
        }
      }
      return next;
    });
  }

  function changeBranch(id: string) {
    setBranchId(id);
    setInvoices(null);
    setInvoiceId("");
    setCandidates([]);
    if (rows.length > 0) {
      setRows([]);
      setNotice("A lista foi limpa: o preço da etiqueta é o da filial escolhida. Puxe os produtos de novo.");
    }
  }

  function changeSource(next: Source) {
    setSource(next);
    setCandidates([]);
    setError(undefined);
    if (next === "invoice" && invoices === null && branchId) {
      startTransition(async () => {
        const result = await listInvoices(branchId);
        if (result.error) setError(result.error);
        else {
          setInvoices(result.invoices ?? []);
          setInvoiceId(result.invoices?.[0]?.id ?? "");
        }
      });
    }
  }

  function pull() {
    const filter: ProductFilter =
      source === "search" ? { source, query: query.trim() }
      : source === "price_changed" ? { source, since: `${since}T00:00:00-03:00` }
      : source === "discount" ? (mode === "starting" ? { source, mode, from: `${from}T00:00:00-03:00`, to: `${to}T23:59:59-03:00` } : { source, mode })
      : source === "invoice" ? { source, invoiceId }
      : { source };
    setError(undefined);
    setNotice("");
    setCandidates([]);
    startTransition(async () => {
      const result = await pullProducts(branchId, filter);
      if (result.error || !result.items) {
        setError(result.error);
        return;
      }
      if (result.items.length === 0) {
        setNotice("Nenhum produto encontrado com este filtro.");
        return;
      }
      if (source === "search" && result.items.length > 1) {
        // Mais de um produto com o que foi digitado: a pessoa escolhe quais entram.
        setCandidates(result.items);
        if (result.truncated) setNotice("Há mais produtos do que cabe mostrar: refine a busca.");
        return;
      }
      add(result.items, (item) => (source === "invoice" && useInvoiceQuantity ? Math.ceil(item.invoice_quantity ?? 1) : 1));
      if (source === "search") setQuery("");
      setNotice(
        result.truncated
          ? "Foram trazidos os 1.000 primeiros produtos. Imprima esta parte e refine o filtro para o restante."
          : `${result.items.length} produto(s) na lista.`,
      );
    });
  }

  function print() {
    if (!template || rows.length === 0) return;
    setError(undefined);
    setNotice("");
    startTransition(async () => {
      const result = await recordPrint(branchId, template.id, rows.map((row) => ({ productId: row.product_id, quantity: row.quantity })));
      if (result.error) {
        setError(result.error);
        return;
      }
      setPrinting(true);
    });
  }

  if (branches.length === 0) {
    return <p className={styles.hint}>Para emitir etiquetas é preciso a permissão de consultar produtos em alguma filial.</p>;
  }
  if (active.length === 0) {
    return <p className={styles.hint}>Nenhum modelo de etiqueta ativo ainda. Crie um na aba Modelos para poder emitir.</p>;
  }

  const canPull =
    !pending && branchId !== "" &&
    (source === "search" ? query.trim() !== "" : source === "invoice" ? invoiceId !== "" : source === "discount" && mode === "starting" ? from !== "" && to !== "" && from <= to : source === "price_changed" ? since !== "" : true);
  const previewScale = template ? Math.min(1, 520 / (template.page_width * PX_PER_MM)) : 1;
  const firstPage = pages[0] ?? (template ? Array.from({ length: Math.min(startAt - 1, perPage - 1) }, () => null) : []);
  const previewCells = template ? Array.from({ length: perPage }, (_, index) => firstPage[index] ?? null) : [];

  return (
    <div className={styles.stack}>
      <fieldset className={styles.fieldset}>
        <legend>1. Produtos</legend>
        <div className={look.fields}>
          {branches.length > 1 && (
            <label>
              Filial (o preço da etiqueta é o dela)
              <select value={branchId} onChange={(event) => changeBranch(event.target.value)}>
                {branches.map((branch) => (
                  <option key={branch.id} value={branch.id}>{branch.name}</option>
                ))}
              </select>
            </label>
          )}
          <label>
            Puxar por
            <select value={source} onChange={(event) => changeSource(event.target.value as Source)}>
              {SOURCES.map((item) => (
                <option key={item.value} value={item.value}>{item.label}</option>
              ))}
            </select>
          </label>
          {source === "search" && (
            <label className={look.wide}>
              Produto
              <input
                value={query}
                maxLength={100}
                autoFocus
                placeholder="Nome, código ou código de barras"
                onChange={(event) => setQuery(event.target.value)}
                onKeyDown={(event) => {
                  if (event.key === "Enter" && canPull) pull();
                }}
              />
            </label>
          )}
          {source === "price_changed" && (
            <label>
              Alterados desde
              <input type="date" value={since} max={day(0)} onChange={(event) => setSince(event.target.value)} />
            </label>
          )}
          {source === "discount" && (
            <>
              <label>
                Quais descontos
                <select value={mode} onChange={(event) => setMode(event.target.value as "current" | "starting")}>
                  <option value="current">Valendo hoje</option>
                  <option value="starting">Que começam no período</option>
                </select>
              </label>
              {mode === "starting" && (
                <>
                  <label>
                    De
                    <input type="date" value={from} onChange={(event) => setFrom(event.target.value)} />
                  </label>
                  <label>
                    Até
                    <input type="date" value={to} min={from} onChange={(event) => setTo(event.target.value)} />
                  </label>
                </>
              )}
            </>
          )}
          {source === "invoice" && (
            <>
              <label className={look.wide}>
                Nota
                <select value={invoiceId} onChange={(event) => setInvoiceId(event.target.value)} disabled={!invoices?.length}>
                  {invoices === null && <option value="">Carregando...</option>}
                  {invoices?.length === 0 && <option value="">Nenhuma nota lançada nos últimos 60 dias</option>}
                  {invoices?.map((invoice) => (
                    <option key={invoice.id} value={invoice.id}>
                      {invoice.number} · {invoice.emitter_name} · {brDate(invoice.issued_at)}
                    </option>
                  ))}
                </select>
              </label>
              <label className={styles.check}>
                <input type="checkbox" checked={useInvoiceQuantity} onChange={(event) => setUseInvoiceQuantity(event.target.checked)} />
                Uma etiqueta por unidade da nota
              </label>
            </>
          )}
        </div>
        <p className={styles.hint}>{SOURCES.find((item) => item.value === source)?.hint}</p>
        <div className={styles.inline}>
          <button type="button" onClick={pull} disabled={!canPull}>
            {pending ? "Buscando..." : source === "search" ? "Buscar" : "Puxar produtos"}
          </button>
        </div>
        {candidates.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Código</th>
                  <th>Produto</th>
                  <th>Código de barras</th>
                  <th>Preço</th>
                  <th>
                    <button type="button" className="secondary" onClick={() => { add(candidates); setCandidates([]); setQuery(""); }}>
                      Adicionar todos
                    </button>
                  </th>
                </tr>
              </thead>
              <tbody>
                {candidates.map((item) => (
                  <tr key={item.product_id}>
                    <td>{item.code}</td>
                    <td>{item.name}</td>
                    <td>{item.barcode ?? ""}</td>
                    <td>{money(item.data["product.price"])}</td>
                    <td>
                      <button
                        type="button"
                        onClick={() => {
                          add([item]);
                          setCandidates((current) => current.filter((other) => other.product_id !== item.product_id));
                        }}
                      >
                        Adicionar
                      </button>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </fieldset>

      {notice && <p className={styles.hint} role="status">{notice}</p>}
      <ErrorNotice error={error} />

      <fieldset className={styles.fieldset}>
        <legend>2. Lista de etiquetas</legend>
        {rows.length === 0 ? (
          <p className={styles.hint}>Nenhum produto na lista ainda. Puxe os produtos acima.</p>
        ) : (
          <>
            <div className={styles.inline}>
              <span>
                {rows.length} produto(s) · {total} etiqueta(s)
                {template ? ` · ${pages.length} folha(s)` : ""}
              </span>
              <label className={styles.inline}>
                Mesma quantidade para todos
                <input
                  type="number"
                  min={1}
                  max={999}
                  style={{ width: "5rem" }}
                  placeholder="Qtd."
                  onChange={(event) => {
                    if (event.target.value === "") return;
                    const quantity = labelQuantity(event.target.value);
                    setRows((current) => current.map((row) => ({ ...row, quantity })));
                  }}
                />
              </label>
              <button type="button" className="secondary" onClick={() => { setRows([]); setNotice(""); }}>
                Limpar lista
              </button>
            </div>
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Código</th>
                    <th>Produto</th>
                    <th>Código de barras</th>
                    <th>Preço</th>
                    <th>Com desconto</th>
                    <th>Observação</th>
                    <th>Etiquetas</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  {rows.map((row) => (
                    <tr key={row.product_id}>
                      <td>{row.code}</td>
                      <td>{row.name}</td>
                      <td>{row.barcode ?? <span className={styles.hint}>sem código</span>}</td>
                      <td>{row.data["product.price"] == null ? <span className={styles.hint}>sem preço</span> : money(row.data["product.price"])}</td>
                      <td>
                        {row.data["discount.price"] == null ? "" : `${money(row.data["discount.price"])} · ${row.discount_name ?? ""}`}
                        {Number(row.data["discount.min_quantity"]) > 1 ? ` (a partir de ${row.data["discount.min_quantity"]} un.)` : ""}
                      </td>
                      <td>
                        {row.scheduled_for
                          ? `Preço novo vale em ${brDate(row.scheduled_for)} (hoje: ${money(row.current_price)})`
                          : row.changed_at
                            ? `Preço alterado em ${dateTime(row.changed_at)}`
                            : ""}
                      </td>
                      <td>
                        <input
                          type="number"
                          min={1}
                          max={999}
                          value={row.quantity}
                          style={{ width: "5rem" }}
                          aria-label={`Etiquetas de ${row.name}`}
                          onChange={(event) => {
                            const quantity = labelQuantity(event.target.value);
                            setRows((current) => current.map((other) => (other.product_id === row.product_id ? { ...other, quantity } : other)));
                          }}
                        />
                      </td>
                      <td>
                        <button
                          type="button"
                          className="secondary"
                          aria-label={`Tirar ${row.name} da lista`}
                          onClick={() => setRows((current) => current.filter((other) => other.product_id !== row.product_id))}
                        >
                          Tirar
                        </button>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </>
        )}
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>3. Modelo e impressão</legend>
        <div className={look.fields}>
          <label className={look.wide}>
            Modelo
            <select value={templateId} onChange={(event) => { setTemplateId(event.target.value); setStartAt(1); }}>
              {active.map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name} · {item.columns} × {item.rows} por folha
                </option>
              ))}
            </select>
          </label>
          {perPage > 1 && (
            <label>
              Começar na etiqueta nº
              <input
                type="number"
                min={1}
                max={perPage}
                value={startAt}
                onChange={(event) => setStartAt(Math.min(Math.max(Math.floor(Number(event.target.value)) || 1, 1), perPage))}
              />
            </label>
          )}
        </div>
        {perPage > 1 && (
          <p className={styles.hint}>
            Para aproveitar uma folha já usada, informe a primeira etiqueta livre (contando da esquerda para a direita, de cima para baixo).
          </p>
        )}
        {priceless > 0 && (
          <p className={styles.warning}>{priceless} produto(s) da lista saem sem nenhum preço nesta etiqueta. Tire-os da lista ou escolha outro modelo.</p>
        )}
        {withoutPhone && (
          <p className={styles.warning}>Esta filial não tem WhatsApp conectado: o QR Code do WhatsApp sai em branco. Conecte o número ou digite-o no modelo.</p>
        )}
        {usesDiscount && withoutDiscount > 0 && rows.length > 0 && (
          <p className={styles.warning}>
            {withoutDiscount} produto(s) da lista não têm desconto: neles os campos de desconto deste modelo saem em branco.
          </p>
        )}
        {total > MAX_LABELS && <p className={styles.warning}>São {total} etiquetas; o limite por emissão é {MAX_LABELS.toLocaleString("pt-BR")}. Divida a lista.</p>}
        <div className={styles.inline}>
          <button type="button" onClick={print} disabled={pending || printing || rows.length === 0 || !template || total > MAX_LABELS}>
            {printing ? "Preparando..." : `Imprimir ${total || ""} etiqueta(s)`}
          </button>
        </div>
        <p className={styles.hint}>
          Na janela de impressão do navegador, escolha a impressora, o papel do tamanho da folha do modelo, escala 100% e sem margens.
        </p>
        {template && (
          <>
            <p className={styles.hint}>Prévia da primeira folha{pages.length > 1 ? ` (de ${pages.length})` : ""}:</p>
            <div
              className={look.sheet}
              style={{ width: template.page_width * PX_PER_MM * previewScale, height: template.page_height * PX_PER_MM * previewScale, overflow: "hidden" }}
            >
              <div style={{ transform: `scale(${previewScale})`, transformOrigin: "top left" }}>
                <Sheet template={template} cells={previewCells} outline />
              </div>
            </div>
          </>
        )}
      </fieldset>

      {printing && template &&
        createPortal(
          <div id={PRINT_ROOT}>
            <style>{`
              #${PRINT_ROOT} { position: absolute; left: -100000px; top: 0; }
              @page { size: ${template.page_width}mm ${template.page_height}mm; margin: 0; }
              @media print {
                html, body { margin: 0 !important; padding: 0 !important; background: #fff !important; }
                body > *:not(#${PRINT_ROOT}) { display: none !important; }
                #${PRINT_ROOT} { position: static; }
                /* Um fio a menos que a folha: no tamanho exato o navegador abre uma página em branco a mais. */
                #${PRINT_ROOT} .label-sheet { height: ${template.page_height - 0.4}mm; overflow: hidden; break-inside: avoid; break-after: page; page-break-after: always; }
                #${PRINT_ROOT} .label-sheet:last-child { break-after: auto; page-break-after: auto; }
              }
            `}</style>
            {pages.map((cells, index) => (
              <div className="label-sheet" key={index}>
                <Sheet template={template} cells={cells} />
              </div>
            ))}
          </div>,
          document.body,
        )}
    </div>
  );
}
