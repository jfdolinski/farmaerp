"use client";

import { Fragment, useActionState, useCallback, useEffect, useId, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import {
  acceptCheckin,
  CheckinComparison,
  CheckinState,
  compareCheckin,
  finishSuggestedCheckin,
  setCheckinFraction,
  submitCheckin,
  suggestCheckin,
} from "./checkin-actions";
import local from "./checkin.module.css";
import { useScanBarHeight } from "./scan-bar";
import { filterItems, itemForBarcode, looksLikeBarcode, parseQuantity, plusOne, refreshSuggested, statusAgainst } from "./checkin-scan";
import { BatchForm } from "./ui";
import { dateTimeText, moneyText, quantityText } from "./format";
import { formatDecimalText, QUANTITY } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";

export interface CheckinItem {
  item_id: string;
  item_number: number;
  description: string;
  supplier_code: string;
  barcode: string | null;
  unit: string;
  product_name?: string;
  divergent?: boolean;
  invoice_quantity?: number;
  counted_quantity?: number;
  /** Unidades de estoque em 1 unidade da nota (vínculo do fornecedor, código de barras ou produto). */
  fraction?: number;
  fraction_editable?: boolean;
  /** Códigos de barras do produto ligado: o leitor acha o item por eles também. */
  barcodes?: string[];
  batch_required?: boolean;
  /** Os lotes informados; a quantidade só vem com a conferência terminada (a comparação a traz quando confere). */
  batches?: { number: string; quantity?: number; expires_on: string; manufactured_on?: string | null }[];
  invoice_stock?: number;
  counted_stock?: number;
}

export interface Checkin {
  status: "divergent" | "done" | "accepted" | null;
  attempts: number | null;
  blocker: "status" | "cancelled" | "unlinked" | "unconfirmed" | null;
  counted_by: string | null;
  counted_at: string | null;
  accepted_by: string | null;
  accepted_at: string | null;
  accept_reason: string | null;
  can_count: boolean;
  can_accept: boolean;
  /** A última conferência foi pela quantidade da nota, sem contagem. */
  by_invoice?: boolean | null;
  /** A última conferência foi feita em grupo, com outras notas do fornecedor. */
  grouped?: boolean;
  /** Pode conferir pela quantidade da nota (permissão própria). */
  can_fill?: boolean;
  /** Quem liga códigos de fornecedor muda o fracionamento, com a conferência por terminar. */
  can_edit_fraction?: boolean;
  items: CheckinItem[];
  shortages: { item_number: number; description: string; quantity: number; value: number; status: string }[];
}

const BLOCKERS: Record<string, string> = {
  status: "A nota não está mais em conferência.",
  cancelled: "A nota foi cancelada pelo emitente.",
  unlinked: "Ligue todos os itens a produtos (aba Itens) antes de conferir.",
  unconfirmed: "Espere a confirmação da Sefaz antes de conferir.",
};

/** Fracionamento editável da linha: grava no vínculo do fornecedor ao sair do campo (ou Enter). */
function FractionCell({ invoiceId, item, editable }: { invoiceId: string; item: CheckinItem; editable: boolean }) {
  const [value, setValue] = useState(String(item.fraction ?? 1).replace(".", ","));
  const [saving, startSaving] = useTransition();
  const [error, setError] = useState<ApiError | undefined>();
  const original = String(item.fraction ?? 1).replace(".", ",");
  if (!editable) return <>{quantityText(item.fraction ?? 1)}</>;
  const save = (text = value) => {
    if (text.trim() === original) return;
    startSaving(async () => {
      const result = await setCheckinFraction(invoiceId, item.item_id, text);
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
        aria-label={`Fracionamento do item ${item.item_number} (unidades de estoque em 1 ${item.unit})`}
        onClick={(event) => event.stopPropagation()}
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

/**
 * A contagem cega, com leitor: o campo do topo filtra a lista por qualquer coluna e, quando recebe um
 * código de barras, soma 1 (unidade de estoque) no item. O item bipado fica em destaque até outro.
 * A quantidade da nota não aparece, a não ser que quem tem a permissão peça a sugestão: aí os campos
 * vêm com as quantidades da nota e o usuário revisa e clica em Finalizar.
 */
function CountForm({ invoiceId, checkin }: { invoiceId: string; checkin: Checkin }) {
  const scanBar = useScanBarHeight();
  const [suggested, setSuggested] = useState<Record<string, number> | null>(null);
  const suggestedRef = useRef<Record<string, number> | null>(null);
  const [state, action, pending] = useActionState<CheckinState, FormData>(async (previous, form) => {
    if (!suggestedRef.current) return submitCheckin(previous, form);
    // Os campos da contagem (q-<id do item>) apontam para o formulário.
    const counts = [...form.entries()]
      .filter(([key]) => key.startsWith("q-"))
      .map(([key, value]) => ({ id: key.slice(2), value: String(value) }));
    const answer = await finishSuggestedCheckin([invoiceId], counts);
    return { error: answer.error, result: answer.result };
  }, {});
  const recount = checkin.status === "divergent";
  // Sem a permissão da contagem, os campos só aparecem depois da sugestão.
  const editable = checkin.can_count || suggested !== null;
  const [counts, setCounts] = useState<Record<string, string>>({});
  const [search, setSearch] = useState("");
  const [hit, setHit] = useState<string | null>(null);
  const [feedback, setFeedback] = useState<{ kind: "hit" | "miss"; text: string } | null>(null);
  const [openLots, setOpenLots] = useState<string | null>(null);
  const rows = useRef<Record<string, HTMLTableRowElement | null>>({});
  const formId = useId();
  const [missing, setMissing] = useState(0);
  const visible = filterItems(checkin.items, search);
  // A cor da linha vem do servidor (abaixo, confere ou passou), sem a quantidade da nota.
  const [comparisons, setComparisons] = useState<Record<string, CheckinComparison & { value: string }>>({});
  const countsRef = useRef<Record<string, string>>({});
  const timers = useRef<Record<string, ReturnType<typeof setTimeout>>>({});

  const compare = useCallback(
    (itemId: string, value: string, delay: number) => {
      clearTimeout(timers.current[itemId]);
      if (Number.isNaN(parseQuantity(value))) return;
      // Sem a permissão da contagem, compara com a sugestão na tela (sem os lotes, como antes).
      if (!checkin.can_count) {
        const status = statusAgainst(value, suggestedRef.current?.[itemId]);
        setComparisons((previous) => ({ ...previous, [itemId]: { status, value } }));
        return;
      }
      timers.current[itemId] = setTimeout(async () => {
        const result = await compareCheckin(invoiceId, itemId, value);
        // Resposta de uma contagem que já mudou: vale a próxima.
        if (countsRef.current[itemId] !== value) return;
        setComparisons((previous) => ({ ...previous, [itemId]: { ...result, value } }));
      }, delay);
    },
    [invoiceId, checkin.can_count],
  );

  const setCount = (itemId: string, value: string, delay: number) => {
    countsRef.current = { ...countsRef.current, [itemId]: value };
    setCounts(countsRef.current);
    compare(itemId, value, delay);
  };

  // Ao sair do campo: só o texto, sem conferir de novo (o número é o mesmo).
  const formatCount = (itemId: string) => {
    const text = formatDecimalText(countsRef.current[itemId] ?? "", QUANTITY);
    if (text === (countsRef.current[itemId] ?? "")) return;
    countsRef.current = { ...countsRef.current, [itemId]: text };
    setCounts(countsRef.current);
  };

  const applySuggestion = (lines: Record<string, number>) => {
    countsRef.current = refreshSuggested(countsRef.current, suggestedRef.current ?? {}, lines);
    suggestedRef.current = lines;
    setSuggested(lines);
    setCounts(countsRef.current);
    for (const [itemId, value] of Object.entries(countsRef.current)) compare(itemId, value, 0);
  };

  // Fracionamento ou lotes salvos (a tela recarrega): refaz a sugestão (o fracionamento muda a
  // quantidade em unidades) e compara de novo o que já foi contado.
  useEffect(() => {
    if (suggestedRef.current) {
      void suggestCheckin([invoiceId]).then((answer) => answer.lines && applySuggestion(answer.lines));
      return;
    }
    for (const [itemId, value] of Object.entries(countsRef.current)) compare(itemId, value, 0);
    // applySuggestion só usa refs e setters.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [checkin, compare, invoiceId]);

  const comparisonOf = (item: CheckinItem) => {
    const comparison = comparisons[item.item_id];
    return comparison && comparison.value === (counts[item.item_id] ?? "") ? comparison : undefined;
  };

  const countOf = (item: CheckinItem) => {
    const value = parseQuantity(counts[item.item_id] ?? "");
    return Number.isNaN(value) ? 0 : value;
  };

  const scan = () => {
    const code = search.trim();
    if (!looksLikeBarcode(code)) return;
    const item = itemForBarcode(checkin.items, code, countOf);
    if (!item) {
      setFeedback({ kind: "miss", text: `O código ${code} não está nesta nota.` });
      setSearch("");
      return;
    }
    const next = plusOne(counts[item.item_id] ?? "");
    setCount(item.item_id, next, 0);
    setHit(item.item_id);
    setFeedback({ kind: "hit", text: `Item ${item.item_number}: ${item.product_name ?? item.description} — contado ${next}.` });
    setSearch("");
    rows.current[item.item_id]?.scrollIntoView({ block: "nearest", behavior: "smooth" });
  };

  return (
    <div className={`${styles.stack} ${local.scanArea}`}>
      {checkin.can_fill && (
        <SuggestButton
          label="Sugerir quantidades da nota"
          suggested={suggested !== null}
          run={async () => {
            const answer = await suggestCheckin([invoiceId]);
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
                // Enter no leitor não envia a conferência: soma o item.
                event.preventDefault();
                scan();
              }
            }}
          />
        </label>
        <p className={`${local.scanFeedback} ${feedback ? local[feedback.kind] : ""}`} role="status" aria-live="polite">
          {feedback?.text ?? "Cada leitura soma 1 unidade de estoque no item. Também dá para digitar a quantidade na linha."}
        </p>
      </div>
      )}
      {suggested ? (
        <p className={styles.hint}>
          As quantidades vieram da nota, em unidades de estoque. Confira, corrija o que for preciso e clique em Finalizar. Se o
          fracionamento de algum item estiver errado, corrija na linha: a sugestão é refeita. A linha fica verde quando confere com a
          nota e vermelha quando passa.
        </p>
      ) : (
        <p className={styles.hint}>
          Conte o que vai entrar no estoque (unidades), não as caixas da nota. O fracionamento diz quantas unidades vêm em 1 unidade
          da nota; se estiver errado, corrija na linha (vale também para as próximas notas desse fornecedor). A quantidade da nota não
          aparece de propósito: a conferência é cega. A linha fica verde quando o contado confere com a nota e vermelha quando passa.
          Itens com controle de lote estão em tom claro: os lotes abrem, com as quantidades, quando a linha fica verde.
        </p>
      )}
      {recount && (
        <p className={styles.warning}>
          A {checkin.attempts}ª contagem não bateu nos itens marcados. Conte de novo; se continuar diferente, quem tem a permissão aceita
          a divergência.
        </p>
      )}
      <div className={`${styles.tableWrap} ${local.scanTable}`}>
        <table>
          <thead>
            <tr>
              <th>Item</th>
              <th>Produto</th>
              <th>Código do fornecedor</th>
              <th>Código de barras</th>
              <th>Unidade da nota</th>
              <th>Fracionamento</th>
              {editable && <th>{suggested ? "Quantidade (unidades)" : "Contado (unidades)"}</th>}
            </tr>
          </thead>
          <tbody>
            {checkin.items.map((item) => {
              const shown = visible.includes(item);
              const lots = item.batch_required === true;
              const comparison = comparisonOf(item);
              const matched = comparison?.status === "match";
              const over = comparison?.status === "over";
              // Os lotes só abrem quando a contagem confere.
              const lotsOpen = lots && matched && openLots === item.item_id;
              const className = [
                hit === item.item_id ? local.hitRow : "",
                lots ? local.lotRow : "",
                matched ? local.matchRow : "",
                over ? local.overRow : "",
              ].filter(Boolean).join(" ");
              return (
                <Fragment key={item.item_id}>
                  <tr
                    ref={(node) => {
                      rows.current[item.item_id] = node;
                    }}
                    className={className || undefined}
                    hidden={!shown}
                    onClick={lots && matched ? () => setOpenLots(lotsOpen ? null : item.item_id) : undefined}
                  >
                    <td>
                      {item.item_number}
                      {item.divergent && <small className={styles.warning}>Não bateu</small>}
                    </td>
                    <td>
                      {item.product_name ?? item.description}
                      {item.product_name && item.product_name !== item.description && <small>{item.description}</small>}
                      {lots && (
                        <small>
                          Controle de lote ·{" "}
                          {matched ? (lotsOpen ? "fechar" : "clique para os lotes") : "os lotes abrem quando a contagem conferir"}
                        </small>
                      )}
                    </td>
                    <td>{item.supplier_code}</td>
                    <td>{item.barcode ?? ""}</td>
                    <td>{item.unit}</td>
                    <td>
                      <FractionCell invoiceId={invoiceId} item={item} editable={checkin.can_edit_fraction === true && item.fraction_editable === true} />
                    </td>
                    {editable && (
                    <td>
                      <input
                        className={local.countInput}
                        name={`q-${item.item_id}`}
                        form={formId}
                        value={counts[item.item_id] ?? ""}
                        inputMode="decimal"
                        pattern="[0-9.]{1,11}(,[0-9]{1,3})?|[0-9]{1,8}(\.[0-9]{1,3})?"
                        aria-label={`Quantidade contada do item ${item.item_number}, em unidades de estoque`}
                        onClick={(event) => event.stopPropagation()}
                        onChange={(event) => {
                          setCount(item.item_id, event.target.value, 350);
                          setHit(item.item_id);
                        }}
                        onBlur={() => formatCount(item.item_id)}
                      />
                      {matched && <small className={local.matchText}>Confere</small>}
                      {over && <small className={local.overText}>Passou da nota</small>}
                      {comparison?.error && <small className={styles.warning}>{comparison.error.message}</small>}
                    </td>
                    )}
                  </tr>
                  {lotsOpen && shown && (
                    <tr className={local.lotPanel}>
                      <td colSpan={editable ? 7 : 6}>
                        <BatchForm
                          itemId={item.item_id}
                          invoiceId={invoiceId}
                          unit={item.unit}
                          open
                          batches={(comparison?.batches ?? []).map((batch) => ({
                            number: batch.number,
                            quantity: batch.quantity,
                            expiresOn: batch.expires_on,
                            manufacturedOn: batch.manufactured_on,
                          }))}
                        />
                      </td>
                    </tr>
                  )}
                </Fragment>
              );
            })}
          </tbody>
        </table>
      </div>
      {visible.length === 0 && <p className={styles.hint}>Nenhum item combina com &quot;{search}&quot;.</p>}
      {/* Os campos da contagem apontam para este formulário: os lotes têm o formulário deles na tabela. */}
      {editable && (
      <form
        id={formId}
        action={action}
        autoComplete="off"
        onSubmit={(event) => {
          const left = checkin.items.filter((item) => (counts[item.item_id] ?? "").trim() === "").length;
          setMissing(left);
          if (left > 0) event.preventDefault();
        }}
      >
        <input type="hidden" name="id" value={invoiceId} />
        {missing > 0 && (
          <p className={styles.warning}>
            {missing === 1 ? "Falta contar 1 item" : `Faltam contar ${missing} itens`}. Item que não veio: digite 0.
          </p>
        )}
        <button type="submit" disabled={pending}>
          {pending ? "Conferindo..." : suggested ? "Finalizar" : recount ? "Enviar a recontagem" : "Fazer check-in"}
        </button>
      </form>
      )}
      {state.result?.status === "done" && <p className={styles.success}>Check-in feito: a contagem bateu com a nota.</p>}
      {state.result?.status === "divergent" && (
        <p className={styles.warning}>
          {state.result.divergent.length} {state.result.divergent.length === 1 ? "item não bateu" : "itens não bateram"} com a nota.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </div>
  );
}

/**
 * Sugestão pela quantidade da nota (permissão própria): só preenche os campos com as quantidades da
 * nota. Não termina nada: o usuário revisa e clica em Finalizar.
 */
export function SuggestButton({ label, suggested, run }: { label: string; suggested: boolean; run: () => Promise<{ error?: ApiError }> }) {
  const [pending, start] = useTransition();
  const [error, setError] = useState<ApiError | undefined>();
  return (
    <div className={local.fillBox}>
      <button type="button" disabled={pending} onClick={() => start(async () => setError((await run()).error))}>
        {pending ? "Buscando..." : suggested ? "Sugerir de novo" : label}
      </button>
      <small>
        Preenche a quantidade de cada linha com a da nota (em unidades de estoque). Nada é gravado: confira, corrija o que for preciso
        e clique em Finalizar.
      </small>
      <ErrorNotice error={error} />
    </div>
  );
}

/** Aceite da divergência, com o motivo: a nota fica como entrada com erro. */
function AcceptForm({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<CheckinState, FormData>(acceptCheckin, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={invoiceId} />
      <p>
        Aceitar a divergência faz a nota entrar como <strong>entrada com erro</strong>: o estoque entra pela quantidade contada (o custo por
        unidade continua o da nota) e a falta vira <strong>devolução ao fornecedor pendente</strong>.
      </p>
      <label>
        Motivo
        <ReasonInput place="purchase.checkin_accept" required rows={2} placeholder="Ex.: faltaram 2 caixas na entrega; motorista ciente" />
      </label>
      <div>
        <button type="submit" disabled={pending}>
          {pending ? "Aceitando..." : "Aceitar a divergência"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function CheckinSection({ invoiceId, checkin }: { invoiceId: string; checkin: Checkin }) {
  const finished = checkin.status === "done" || checkin.status === "accepted";
  return (
    <section className={styles.card}>
      <h2>Conferência (check-in)</h2>
      {checkin.status === "done" && (
        <p className={styles.success}>
          Check-in feito por {checkin.counted_by} em {checkin.counted_at ? dateTimeText(checkin.counted_at) : ""}
          {checkin.grouped ? ", em grupo com outras notas" : ""}:{" "}
          {checkin.by_invoice ? "pela quantidade da nota, sem contagem cega." : "a contagem bateu com a nota."}
        </p>
      )}
      {checkin.status === "accepted" && (
        <p className={styles.warning}>
          Entrada com erro: divergência aceita por {checkin.accepted_by} em {checkin.accepted_at ? dateTimeText(checkin.accepted_at) : ""} (
          {checkin.accept_reason}). O estoque entra pela quantidade contada.
        </p>
      )}
      {!finished && checkin.blocker && <p className={styles.warning}>{BLOCKERS[checkin.blocker] ?? checkin.blocker}</p>}
      {checkin.status === "divergent" && checkin.grouped && (
        <p className={styles.hint}>A última contagem foi em grupo: a diferença do produto ficou nesta nota, a última dele no grupo.</p>
      )}
      {!finished && !checkin.blocker && (checkin.can_count || checkin.can_fill) && <CountForm invoiceId={invoiceId} checkin={checkin} />}
      {!finished && !checkin.blocker && !checkin.can_count && !checkin.can_fill && (
        <p className={styles.hint}>Você não tem permissão para fazer a conferência desta nota.</p>
      )}
      {checkin.status === "divergent" && checkin.can_accept && <AcceptForm invoiceId={invoiceId} />}

      {finished && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Item</th>
                <th>Produto</th>
                <th>Unidade da nota</th>
                <th>Fracionamento</th>
                <th>Na nota (unidades)</th>
                <th>Contado (unidades)</th>
              </tr>
            </thead>
            <tbody>
              {checkin.items.map((item) => (
                <tr key={item.item_id}>
                  <td>{item.item_number}</td>
                  <td>{item.product_name ?? item.description}</td>
                  <td>{item.unit}</td>
                  <td>{quantityText(item.fraction ?? null)}</td>
                  <td>
                    {quantityText(item.invoice_stock ?? null)}
                    <small>{quantityText(item.invoice_quantity ?? null)} {item.unit}</small>
                  </td>
                  <td className={item.divergent ? styles.warning : undefined}>
                    {quantityText(item.counted_stock ?? item.counted_quantity ?? null)}
                    {item.counted_stock !== undefined && <small>{quantityText(item.counted_quantity ?? null)} {item.unit}</small>}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
      {checkin.shortages.length > 0 && (
        <>
          <h3>Devolução ao fornecedor pendente</h3>
          <p className={styles.hint}>A falta da conferência. A NF-e de devolução dessa falta é emitida depois.</p>
          <ul className={styles.bullets}>
            {checkin.shortages.map((shortage) => (
              <li key={shortage.item_number}>
                Item {shortage.item_number} ({shortage.description}): faltaram {quantityText(shortage.quantity)}, {moneyText(shortage.value)}
              </li>
            ))}
          </ul>
        </>
      )}
    </section>
  );
}
