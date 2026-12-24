"use client";

import Link from "next/link";
import { useCallback, useEffect, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { SuggestButton } from "./checkin";
import {
  type CheckinComparison,
  compareGroup,
  finishSuggestedCheckin,
  type GroupResult,
  setGroupFraction,
  submitGroup,
  suggestCheckin,
} from "./checkin-actions";
import local from "./checkin.module.css";
import { useScanBarHeight } from "./scan-bar";
import {
  filterItems,
  itemForBarcode,
  looksLikeBarcode,
  parseQuantity,
  plusOne,
  refreshSuggested,
  type ScanItem,
  statusAgainst,
} from "./checkin-scan";
import { dateText, moneyText, quantityText } from "./format";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";

export interface GroupItem {
  product_id: string;
  product_name: string;
  descriptions: string[];
  supplier_codes: string[];
  units: string[];
  invoice_numbers: number[];
  barcodes: string[];
  /** Só quando é o mesmo em todos os itens do produto. */
  fraction?: number;
  /** Item com vínculo do fornecedor: por ele o fracionamento é corrigido. */
  fraction_item_id?: string;
  batch_required?: boolean;
  /** A última contagem deste produto não bateu em alguma nota. */
  divergent?: boolean;
}

export interface CheckinGroup {
  branch_name: string;
  supplier_name: string;
  can_count: boolean;
  can_fill: boolean;
  can_edit_fraction: boolean;
  invoices: {
    id: string;
    number: number;
    series: number;
    issued_at: string;
    invoice_total: number;
    item_count: number;
    checkin_status: "divergent" | null;
    attempts: number | null;
  }[];
  items: GroupItem[];
}

type Line = GroupItem & ScanItem;

/** A linha do produto no formato do leitor (busca e código de barras). */
const lineOf = (item: GroupItem, index: number): Line => ({
  ...item,
  item_id: item.product_id,
  item_number: index + 1,
  description: item.descriptions.join(" "),
  supplier_code: item.supplier_codes.join(" "),
  barcode: null,
  unit: item.units.join(" / "),
});

/** Fracionamento do produto: muda pelo vínculo do fornecedor (vale para todas as notas dele). */
function GroupFraction({ invoiceIds, item, editable }: { invoiceIds: string[]; item: GroupItem; editable: boolean }) {
  const original = item.fraction === undefined ? "" : String(item.fraction).replace(".", ",");
  const [value, setValue] = useState(original);
  const [saving, startSaving] = useTransition();
  const [error, setError] = useState<ApiError | undefined>();
  if (item.fraction === undefined) return <small>Diferente entre as notas: corrija em cada nota</small>;
  if (!editable || !item.fraction_item_id) return <>{quantityText(item.fraction)}</>;
  const itemId = item.fraction_item_id;
  const save = (text = value) => {
    if (text.trim() === original) return;
    startSaving(async () => {
      const result = await setGroupFraction(invoiceIds, itemId, text);
      setError(result.error);
      if (result.error) setValue(original);
    });
  };
  return (
    <>
      <input
        className={local.fractionInput}
        value={value}
        inputMode="decimal"
        disabled={saving}
        aria-label={`Fracionamento de ${item.product_name} (unidades de estoque em 1 ${item.units[0] ?? "unidade"} da nota)`}
        onChange={(event) => setValue(event.target.value)}
        onBlur={() => {
          const text = formatDecimalText(value, QUANTITY);
          setValue(text);
          save(text);
        }}
        onKeyDown={(event) => {
          if (event.key === "Enter") {
            event.preventDefault();
            save();
          }
        }}
      />
      {saving && <small>Salvando...</small>}
      {error && <small className={styles.warning}>{error.message}</small>}
    </>
  );
}

/** O que aconteceu com cada nota do grupo. */
function Result({ result }: { result: GroupResult }) {
  const divergent = result.invoices.filter((invoice) => invoice.status !== "done");
  return (
    <div className={styles.stack}>
      {divergent.length === 0 ? (
        <p className={styles.success}>Check-in feito: as {result.invoices.length} notas do grupo bateram.</p>
      ) : (
        <p className={styles.warning}>
          {divergent.length === 1 ? "1 nota ficou com diferença" : `${divergent.length} notas ficaram com diferença`}. A falta ou a sobra de
          cada produto fica na última nota dele. Abra a nota para recontar ou aceitar a divergência.
        </p>
      )}
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Nota</th>
              <th>Conferência</th>
            </tr>
          </thead>
          <tbody>
            {result.invoices.map((invoice) => (
              <tr key={invoice.id}>
                <td>
                  <Link href={`/notas/${invoice.id}?aba=conferencia`}>
                    {invoice.number} / {invoice.series}
                  </Link>
                </td>
                <td className={invoice.status === "done" ? undefined : styles.warning}>
                  {invoice.status === "done"
                    ? "Feita"
                    : `Não bateu em ${invoice.divergent === 1 ? "1 item" : `${invoice.divergent} itens`}`}
                </td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <p>
        <Link href="/notas">Voltar para a entrada de mercadoria</Link>
      </p>
    </div>
  );
}

/**
 * Conferência em grupo: várias notas do mesmo fornecedor numa contagem só, com o mesmo produto
 * somado numa linha. Cega como a da nota: a quantidade das notas não aparece.
 */
export function GroupCheckin({ invoiceIds, group }: { invoiceIds: string[]; group: CheckinGroup }) {
  const lines = group.items.map(lineOf);
  const [counts, setCounts] = useState<Record<string, string>>({});
  const [search, setSearch] = useState("");
  const [hit, setHit] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<{ kind: "hit" | "miss"; text: string } | null>(null);
  const [missing, setMissing] = useState(0);
  const [pending, start] = useTransition();
  const [error, setError] = useState<ApiError | undefined>();
  const [result, setResult] = useState<GroupResult | null>(null);
  const [comparisons, setComparisons] = useState<Record<string, CheckinComparison & { value: string }>>({});
  const countsRef = useRef<Record<string, string>>({});
  const timers = useRef<Record<string, ReturnType<typeof setTimeout>>>({});
  const rows = useRef<Record<string, HTMLTableRowElement | null>>({});
  const visible = filterItems(lines, search);
  const idsKey = invoiceIds.join(",");
  // Sugestão pela quantidade das notas (permissão própria): preenche os campos; o usuário revisa e finaliza.
  const scanBar = useScanBarHeight();
  const [suggested, setSuggested] = useState<Record<string, number> | null>(null);
  const suggestedRef = useRef<Record<string, number> | null>(null);
  const editable = group.can_count || suggested !== null;

  const compare = useCallback(
    (productId: string, value: string, delay: number) => {
      clearTimeout(timers.current[productId]);
      if (Number.isNaN(parseQuantity(value))) return;
      // Sem a permissão da contagem, compara com a sugestão na tela.
      if (!group.can_count) {
        const status = statusAgainst(value, suggestedRef.current?.[productId]);
        setComparisons((previous) => ({ ...previous, [productId]: { status, value } }));
        return;
      }
      timers.current[productId] = setTimeout(async () => {
        const answer = await compareGroup(idsKey.split(","), productId, value);
        if (countsRef.current[productId] !== value) return;
        setComparisons((previous) => ({ ...previous, [productId]: { ...answer, value } }));
      }, delay);
    },
    [idsKey, group.can_count],
  );

  const setCount = (productId: string, value: string, delay: number) => {
    countsRef.current = { ...countsRef.current, [productId]: value };
    setCounts(countsRef.current);
    compare(productId, value, delay);
  };
  // Ao sair do campo: só o texto, sem conferir de novo (o número é o mesmo).
  const formatCount = (productId: string) => {
    const text = formatDecimalText(countsRef.current[productId] ?? "", QUANTITY);
    if (text === (countsRef.current[productId] ?? "")) return;
    countsRef.current = { ...countsRef.current, [productId]: text };
    setCounts(countsRef.current);
  };

  const applySuggestion = (next: Record<string, number>) => {
    countsRef.current = refreshSuggested(countsRef.current, suggestedRef.current ?? {}, next);
    suggestedRef.current = next;
    setSuggested(next);
    setCounts(countsRef.current);
    for (const [productId, value] of Object.entries(countsRef.current)) compare(productId, value, 0);
  };

  // Fracionamento salvo (a tela recarrega): refaz a sugestão e compara de novo o que já foi contado.
  useEffect(() => {
    if (suggestedRef.current) {
      void suggestCheckin(idsKey.split(",")).then((answer) => answer.lines && applySuggestion(answer.lines));
      return;
    }
    for (const [productId, value] of Object.entries(countsRef.current)) compare(productId, value, 0);
    // applySuggestion só usa refs e setters.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [group, compare, idsKey]);

  if (result) return <Result result={result} />;

  const countOf = (line: Line) => {
    const value = parseQuantity(counts[line.product_id] ?? "");
    return Number.isNaN(value) ? 0 : value;
  };
  const scan = () => {
    const code = search.trim();
    if (!looksLikeBarcode(code)) return;
    const line = itemForBarcode(lines, code, countOf);
    if (!line) {
      setFeedback({ kind: "miss", text: `O código ${code} não está nas notas do grupo.` });
      setSearch("");
      return;
    }
    const next = plusOne(counts[line.product_id] ?? "");
    setCount(line.product_id, next, 0);
    setHit(line.product_id);
    setFeedback({ kind: "hit", text: `${line.product_name} — contado ${next}.` });
    setSearch("");
    rows.current[line.product_id]?.scrollIntoView({ block: "nearest", behavior: "smooth" });
  };
  const send = () => {
    const left = lines.filter((line) => (counts[line.product_id] ?? "").trim() === "").length;
    setMissing(left);
    if (left > 0) return;
    start(async () => {
      if (suggestedRef.current) {
        const answer = await finishSuggestedCheckin(invoiceIds, lines.map((line) => ({ id: line.product_id, value: counts[line.product_id] ?? "" })));
        setError(answer.error);
        if (answer.group) setResult(answer.group);
        return;
      }
      const answer = await submitGroup(invoiceIds, lines.map((line) => ({ productId: line.product_id, value: counts[line.product_id] ?? "" })));
      setError(answer.error);
      if (answer.result) setResult(answer.result);
    });
  };
  const recount = group.invoices.some((invoice) => invoice.checkin_status === "divergent");

  return (
    <div className={`${styles.stack} ${local.scanArea}`}>
      <p>
        <strong>{group.supplier_name}</strong> · {group.branch_name} · {group.invoices.length} notas
      </p>
      <ul className={local.groupNotes} aria-label="Notas do grupo">
        {group.invoices.map((invoice) => (
          <li key={invoice.id}>
            <Link href={`/notas/${invoice.id}`}>
              {invoice.number} / {invoice.series}
            </Link>{" "}
            · {dateText(invoice.issued_at)} · {moneyText(invoice.invoice_total)} · {invoice.item_count}{" "}
            {invoice.item_count === 1 ? "item" : "itens"}
            {invoice.checkin_status === "divergent" && <small className={styles.warning}> · não bateu na última contagem</small>}
          </li>
        ))}
      </ul>
      {group.can_fill && (
        <SuggestButton
          label="Sugerir quantidades das notas"
          suggested={suggested !== null}
          run={async () => {
            const answer = await suggestCheckin(invoiceIds);
            if (answer.lines) applySuggestion(answer.lines);
            return { error: answer.error };
          }}
        />
      )}
      {editable && (
        <div ref={scanBar} className={local.scanBar}>
          <label>
            Buscar ou passar o código de barras
            <input
              value={search}
              autoFocus
              placeholder="Código de barras, produto, código do fornecedor..."
              onChange={(event) => setSearch(event.target.value)}
              onKeyDown={(event) => {
                if (event.key === "Enter") {
                  event.preventDefault();
                  scan();
                }
              }}
            />
          </label>
          <p className={`${local.scanFeedback} ${feedback ? local[feedback.kind] : ""}`} role="status" aria-live="polite">
            {feedback?.text ?? "Cada leitura soma 1 unidade de estoque no produto. Também dá para digitar a quantidade na linha."}
          </p>
        </div>
      )}
      <p className={styles.hint}>
        {suggested
          ? "As quantidades vieram das notas, somadas por produto em unidades de estoque. Confira, corrija o que for preciso e clique em Finalizar."
          : "O mesmo produto de várias notas aparece numa linha só: conte tudo o que chegou dele (em unidades de estoque). A quantidade das notas não aparece de propósito."} Se faltar ou sobrar, a diferença fica na última nota do produto, que segue para a
        recontagem ou o aceite. Os lotes são informados em cada nota.
      </p>
      {recount && <p className={styles.warning}>Há nota do grupo com contagem que não bateu: os produtos marcados precisam ser contados de novo.</p>}
      <div className={`${styles.tableWrap} ${local.scanTable}`}>
        <table>
          <thead>
            <tr>
              <th>Produto</th>
              <th>Notas</th>
              <th>Código do fornecedor</th>
              <th>Unidade da nota</th>
              <th>Fracionamento</th>
              {editable && <th>{suggested ? "Quantidade (unidades)" : "Contado (unidades)"}</th>}
            </tr>
          </thead>
          <tbody>
            {lines.map((line) => {
              const comparison = comparisons[line.product_id];
              const current = comparison && comparison.value === (counts[line.product_id] ?? "") ? comparison : undefined;
              const matched = current?.status === "match";
              const over = current?.status === "over";
              const className = [hit === line.product_id ? local.hitRow : "", matched ? local.matchRow : "", over ? local.overRow : ""]
                .filter(Boolean)
                .join(" ");
              return (
                <tr
                  key={line.product_id}
                  ref={(node) => {
                    rows.current[line.product_id] = node;
                  }}
                  className={className || undefined}
                  hidden={!visible.includes(line)}
                >
                  <td>
                    {line.product_name}
                    {line.descriptions.filter((text) => text !== line.product_name).map((text) => (
                      <small key={text}>{text}</small>
                    ))}
                    {line.divergent && <small className={styles.warning}>Não bateu</small>}
                    {line.batch_required && <small>Controle de lote: informe os lotes em cada nota</small>}
                  </td>
                  <td>{line.invoice_numbers.join(", ")}</td>
                  <td>{line.supplier_codes.join(", ")}</td>
                  <td>{line.units.join(" / ")}</td>
                  <td>
                    <GroupFraction invoiceIds={invoiceIds} item={line} editable={group.can_edit_fraction} />
                  </td>
                  {editable && (
                    <td>
                      <input
                        className={local.countInput}
                        value={counts[line.product_id] ?? ""}
                        inputMode="decimal"
                        aria-label={`Quantidade contada de ${line.product_name}, em unidades de estoque`}
                        onChange={(event) => {
                          setCount(line.product_id, event.target.value, 350);
                          setHit(line.product_id);
                        }}
                        onBlur={() => formatCount(line.product_id)}
                      />
                      {matched && <small className={local.matchText}>Confere</small>}
                      {over && <small className={local.overText}>Passou das notas</small>}
                      {current?.error && <small className={styles.warning}>{current.error.message}</small>}
                    </td>
                  )}
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {visible.length === 0 && <p className={styles.hint}>Nenhum produto combina com &quot;{search}&quot;.</p>}
      {editable && (
        <div className={styles.stack}>
          {missing > 0 && (
            <p className={styles.warning}>
              {missing === 1 ? "Falta contar 1 produto" : `Faltam contar ${missing} produtos`}. Produto que não veio: digite 0.
            </p>
          )}
          <div>
            <button type="button" disabled={pending} onClick={send}>
              {pending ? "Conferindo..." : suggested ? "Finalizar" : recount ? "Enviar a recontagem do grupo" : "Fazer check-in do grupo"}
            </button>
          </div>
        </div>
      )}
      <ErrorNotice error={error} />
    </div>
  );
}
