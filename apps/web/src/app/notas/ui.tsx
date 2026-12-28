"use client";

import Link from "next/link";
import { FormEvent, useActionState, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import type { CatalogRow } from "../produtos/catalog-results";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import {
  cancelInvoice,
  changeItemFraction,
  discardInvoice,
  giveAwareness,
  importXml,
  itemAction,
  ItemFormState,
  postInvoice,
  ProductOption,
  refreshInvoices,
  refreshSummaries,
  releaseItemCost,
  reverseInvoice,
  saveItemBatches,
  searchCatalog,
  searchProducts,
} from "./actions";
import { formatDecimalOnBlur, formatDecimalText, QUANTITY } from "../shell/decimal-field";
import { ReasonInput } from "../shell/reason-input";
import { DismissedSummaries, SummaryDismissDialog } from "./summary-dismiss";

const MAX_FILES = 20;
const MAX_BYTES = 5 * 1024 * 1024;

interface FileResult {
  name: string;
  id?: string;
  error?: ApiError | { message: string; action: string; code: string; traceId: null; retryable: false };
}

/** Envia um arquivo por vez e mostra o resultado de cada um. */
export function UploadForm() {
  const [results, setResults] = useState<FileResult[]>([]);
  const [busy, setBusy] = useState(false);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    const input = event.currentTarget.elements.namedItem("files") as HTMLInputElement;
    const files = Array.from(input.files ?? []);
    if (files.length === 0) return;
    setBusy(true);
    const done: FileResult[] = [];
    for (const file of files.slice(0, MAX_FILES)) {
      if (file.size > MAX_BYTES) {
        done.push({
          name: file.name,
          error: {
            code: "FA933",
            message: "O arquivo passa do tamanho máximo de 5 MB.",
            action: "Confira se é o XML da nota.",
            traceId: null,
            retryable: false,
          },
        });
      } else {
        done.push({ name: file.name, ...(await importXml(await file.text())) });
      }
      setResults([...done]);
    }
    for (const file of files.slice(MAX_FILES)) {
      done.push({
        name: file.name,
        error: {
          code: "FA005",
          message: `Envie até ${MAX_FILES} arquivos por vez.`,
          action: "Envie este arquivo numa próxima vez.",
          traceId: null,
          retryable: false,
        },
      });
    }
    setResults([...done]);
    setBusy(false);
    input.value = "";
    await refreshInvoices();
  }

  return (
    <form onSubmit={submit} className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Arquivos XML da NF-e
          <input name="files" type="file" accept=".xml,text/xml,application/xml" multiple required />
        </label>
        <button type="submit" disabled={busy}>
          {busy ? "Importando..." : "Importar notas"}
        </button>
      </div>
      <p className={styles.hint}>
        Até {MAX_FILES} arquivos por vez, com até 5 MB cada. A filial é a do CNPJ do destinatário da nota.
      </p>
      {results.length > 0 && (
        <ul className={styles.stack} aria-live="polite">
          {results.map((result, index) => (
            <li key={`${result.name}-${index}`}>
              <strong>{result.name}</strong>{" "}
              {result.id ? (
                <span className={styles.success}>
                  Importada. <Link href={`/notas/${result.id}`}>Conferir</Link>
                </span>
              ) : (
                <ErrorNotice error={result.error as ApiError} />
              )}
            </li>
          ))}
        </ul>
      )}
    </form>
  );
}

export interface ItemRow {
  id: string;
  barcode: string | null;
  description: string;
  product_id: string | null;
}

function BarcodeFields({ item }: { item: ItemRow }) {
  if (item.barcode) {
    return <input type="hidden" name="barcode" value="" />;
  }
  return (
    <div className={styles.inline}>
      <label>
        Código de barras do produto novo
        <input name="barcode" maxLength={30} size={16} />
      </label>
      <label className={styles.check}>
        <input type="checkbox" name="barcodeIsInternal" />
        Código interno da loja
      </label>
    </div>
  );
}

/** Ligar a um produto, duplicar um parecido ou cadastrar pelo Catálogo. */
export function ItemActions({ item, invoiceId }: { item: ItemRow; invoiceId: string }) {
  const [mode, setMode] = useState<"product" | "catalog" | null>(null);
  const [query, setQuery] = useState(item.barcode ?? item.description);
  const [products, setProducts] = useState<ProductOption[]>();
  const [catalog, setCatalog] = useState<CatalogRow[]>();
  const [searchError, setSearchError] = useState<ApiError>();
  const [searching, startSearch] = useTransition();
  // O Catálogo só libera depois de buscar na loja: busca sem resultado ou resultados recusados.
  const [catalogAllowed, setCatalogAllowed] = useState(false);
  const [state, action, pending] = useActionState<ItemFormState, FormData>(itemAction, {});

  const search = (target: "product" | "catalog") =>
    startSearch(async () => {
      setSearchError(undefined);
      if (target === "product") {
        const result = await searchProducts(query);
        setProducts(result.rows);
        setSearchError(result.error);
        if (!result.error && result.rows?.length === 0) setCatalogAllowed(true);
      } else {
        const result = await searchCatalog(query);
        setCatalog(result.rows);
        setSearchError(result.error);
      }
    });

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <button type="button" onClick={() => setMode(mode === "product" ? null : "product")}>
          {item.product_id ? "Trocar produto" : "Ligar a um produto"}
        </button>
        {!item.product_id && (
          <button
            type="button"
            onClick={() => setMode(mode === "catalog" ? null : "catalog")}
            disabled={!catalogAllowed}
            title={catalogAllowed ? undefined : "Busque antes na loja"}
          >
            Cadastrar pelo Catálogo
          </button>
        )}
      </div>
      {mode && (
        <div className={styles.device}>
          <div className={styles.inline}>
            <label>
              {mode === "product" ? "Buscar produto da loja" : "Buscar no Catálogo"}
              <input
                type="search"
                size={30}
                maxLength={200}
                value={query}
                onChange={(event) => setQuery(event.target.value)}
                onKeyDown={(event) => {
                  if (event.key === "Enter") {
                    event.preventDefault();
                    search(mode);
                  }
                }}
              />
            </label>
            <button type="button" onClick={() => search(mode)} disabled={searching}>
              {searching ? "Buscando..." : "Buscar"}
            </button>
          </div>
          <ErrorNotice error={searchError} />
          {mode === "product" && products?.length === 0 && (
            <p className={styles.hint}>
              Nenhum produto encontrado.{!item.product_id && " Agora você pode cadastrar pelo Catálogo."}
            </p>
          )}
          {mode === "product" &&
            products?.map((product) => (
              <form key={product.id} action={action} onSubmit={keepValues(action)} className={styles.stack}>
                <input type="hidden" name="itemId" value={item.id} />
                <input type="hidden" name="invoiceId" value={invoiceId} />
                <input type="hidden" name="productId" value={product.id} />
                <div className={styles.inline}>
                  <span>
                    {product.code} · {product.display_name}
                  </span>
                  <button type="submit" name="intent" value="link" disabled={pending}>
                    Ligar
                  </button>
                  {!item.product_id && (
                    <details>
                      <summary>Duplicar como produto novo</summary>
                      <div className={styles.stack}>
                        <label>
                          Nome do produto novo
                          <input name="displayName" defaultValue={item.description} maxLength={150} size={30} />
                        </label>
                        <BarcodeFields item={item} />
                        <div>
                          <button type="submit" name="intent" value="duplicate" disabled={pending}>
                            Duplicar e ligar
                          </button>
                        </div>
                      </div>
                    </details>
                  )}
                </div>
              </form>
            ))}
          {mode === "product" && !item.product_id && products && products.length > 0 && (
            <div>
              <button
                type="button"
                onClick={() => {
                  setCatalogAllowed(true);
                  setMode("catalog");
                }}
              >
                Nenhum destes serve
              </button>
            </div>
          )}
          {mode === "catalog" && catalog?.length === 0 && <p className={styles.hint}>Nenhum item encontrado no Catálogo.</p>}
          {mode === "catalog" &&
            catalog?.map((row) => (
              <form key={row.id} action={action} onSubmit={keepValues(action)} className={styles.stack}>
                <input type="hidden" name="itemId" value={item.id} />
                <input type="hidden" name="invoiceId" value={invoiceId} />
                <input type="hidden" name="catalogProductId" value={row.id} />
                <div className={styles.inline}>
                  <span>
                    {row.name}
                    {row.manufacturer && <small> · {row.manufacturer}</small>}
                  </span>
                  {row.product_id ? (
                    <span className={styles.hint}>Já cadastrado na loja: use Ligar a um produto.</span>
                  ) : row.pending ? (
                    <span className={styles.hint}>Pendente no Catálogo: aguarde o cadastro ser completado lá.</span>
                  ) : (
                    <details>
                      <summary>Cadastrar com este item</summary>
                      <div className={styles.stack}>
                        <label>
                          Nome de exibição
                          <input name="displayName" defaultValue={row.name} required maxLength={150} size={30} />
                        </label>
                        <BarcodeFields item={item} />
                        <div>
                          <button type="submit" name="intent" value="catalog" disabled={pending}>
                            Cadastrar e ligar
                          </button>
                        </div>
                      </div>
                    </details>
                  )}
                </div>
              </form>
            ))}
        </div>
      )}
      <ErrorNotice error={state.error} />
      {state.notice && (
        <p className={styles.success} role="status">
          {state.notice}
        </p>
      )}
    </div>
  );
}

export function DiscardForm({ invoiceId }: { invoiceId: string }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(discardInvoice, {});
  return (
    <details className={styles.reason}>
      <summary>Descartar esta nota</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="id" value={invoiceId} />
        <label>
          Motivo
          <ReasonInput place="purchase.discard" required size={40} />
        </label>
        <p className={styles.hint}>
          A nota sai da lista e a chave fica livre para importar de novo. O XML continua guardado.
        </p>
        <div>
          <button type="submit" className={styles.danger} disabled={pending}>
            Descartar nota
          </button>
        </div>
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

function Notice({ state }: { state: ItemFormState }) {
  return (
    <>
      <ErrorNotice error={state.error} />
      {state.notice && (
        <p className={styles.success} role="status">
          {state.notice}
        </p>
      )}
    </>
  );
}

/** Lança a nota inteira. Com pendência, o botão fica desligado e a lista diz o que falta. */
export function PostForm({ invoiceId, blockers }: { invoiceId: string; blockers: string[] }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(postInvoice, {});
  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="id" value={invoiceId} />
      {blockers.length > 0 ? (
        <>
          <p className={styles.warning}>Antes de lançar, resolva:</p>
          <ul className={styles.bullets}>
            {blockers.map((blocker) => (
              <li key={blocker}>{blocker}</li>
            ))}
          </ul>
        </>
      ) : (
        <p className={styles.hint}>
          Todos os itens entram no estoque de uma vez, com o custo médio e o PMC atualizados. Se precisar, o lançamento
          pode ser estornado.
        </p>
      )}
      <div>
        <button type="submit" disabled={pending || blockers.length > 0}>
          {pending ? "Lançando..." : "Lançar nota no estoque"}
        </button>
      </div>
      <Notice state={state} />
    </form>
  );
}

export function ReverseForm({ invoiceId, canNegative }: { invoiceId: string; canNegative: boolean }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(reverseInvoice, {});
  return (
    <details className={styles.reason}>
      <summary>Estornar o lançamento</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="id" value={invoiceId} />
        <label>
          Motivo
          <ReasonInput place="purchase.reverse" required size={40} />
        </label>
        <p className={styles.hint}>
          Tira do estoque tudo o que esta nota pôs e refaz o custo médio. A nota volta para a conferência.{" "}
          <NegativeHint canNegative={canNegative} />
        </p>
        <div>
          <button type="submit" className={styles.danger} disabled={pending}>
            Estornar
          </button>
        </div>
        <Notice state={state} />
      </form>
    </details>
  );
}

/** O que acontece quando parte do que a nota pôs no estoque já saiu. */
function NegativeHint({ canNegative }: { canNegative: boolean }) {
  return canNegative
    ? "Se parte do que entrou já foi vendida ou baixada, o estoque fica negativo e o seu nome fica registrado."
    : "Se parte do que entrou já foi vendida ou baixada, só quem pode deixar o estoque negativo consegue fazer isso.";
}

/** Cancela a nota. Lançada, sai do estoque; a nota fica guardada como cancelada e não volta para a conferência. */
export function CancelForm({ invoiceId, posted, canNegative }: { invoiceId: string; posted: boolean; canNegative: boolean }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(cancelInvoice, {});
  return (
    <details className={styles.reason}>
      <summary>Cancelar esta nota</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="id" value={invoiceId} />
        <label>
          Motivo
          <ReasonInput place="purchase.cancel" required size={40} />
        </label>
        <p className={styles.hint}>
          {posted
            ? "Tira do estoque tudo o que esta nota pôs e refaz o custo médio. "
            : "A nota deixa de poder ser lançada. "}
          A nota continua na lista como cancelada, com o motivo, e o mesmo XML não entra de novo.{" "}
          {posted && <NegativeHint canNegative={canNegative} />}
        </p>
        <div>
          <button type="submit" className={styles.danger} disabled={pending}>
            Cancelar nota
          </button>
        </div>
        <Notice state={state} />
      </form>
    </details>
  );
}

/** Novo fracionamento de um item da nota lançada: o estoque, o custo e o vínculo com o fornecedor acompanham. */
export function FractionForm({
  itemId,
  invoiceId,
  unit,
  quantity,
  fraction,
  canNegative,
}: {
  itemId: string;
  invoiceId: string;
  unit: string;
  quantity: string;
  fraction: string;
  canNegative: boolean;
}) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(changeItemFraction, {});
  const [value, setValue] = useState("");
  const parsed = Number(value.replace(",", "."));
  const preview = value !== "" && Number.isFinite(parsed) && parsed > 0 ? Math.round(Number(quantity) * parsed * 1000) / 1000 : null;
  return (
    <details className={styles.reason}>
      <summary>Alterar fracionamento</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="itemId" value={itemId} />
        <input type="hidden" name="invoiceId" value={invoiceId} />
        <label>
          Unidades por {unit} (hoje {fraction.replace(".", ",").replace(/,?0+$/, "")})
          <input name="fraction" required inputMode="decimal" size={10} value={value} onChange={(event) => setValue(event.target.value)} onBlur={() => setValue(formatDecimalText(value, QUANTITY))} />
        </label>
        {preview !== null && (
          <p className={styles.hint} role="status">
            O item passa a pôr {String(preview).replace(".", ",")} unidades no estoque.
          </p>
        )}
        <label>
          Motivo
          <ReasonInput place="purchase.fraction" required size={40} />
        </label>
        <p className={styles.hint}>
          A diferença entra ou sai do estoque nos mesmos lotes, o custo do item e o custo médio são refeitos, e as
          próximas notas deste fornecedor já vêm com o novo fracionamento. <NegativeHint canNegative={canNegative} />
        </p>
        <div>
          <button type="submit" disabled={pending}>
            Alterar fracionamento
          </button>
        </div>
        <Notice state={state} />
      </form>
    </details>
  );
}

export interface BatchValue {
  number: string;
  quantity: number | string;
  manufacturedOn: string | null;
  expiresOn: string;
}

/** Lotes do item na unidade da nota. Começa com os lotes em uso; a soma precisa fechar com o item. */
export function BatchForm({
  itemId,
  invoiceId,
  unit,
  batches,
  open,
}: {
  itemId: string;
  invoiceId: string;
  unit: string;
  batches: BatchValue[];
  open: boolean;
}) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(saveItemBatches, {});
  const [rows, setRows] = useState(() =>
    (batches.length > 0 ? batches : [{ number: "", quantity: "", manufacturedOn: null, expiresOn: "" }]).map(
      (batch, index) => ({ key: index, ...batch }),
    ),
  );
  const [nextKey, setNextKey] = useState(rows.length);
  // Aberto de início quando falta lote; depois, quem decide é a pessoa, para o aviso não sumir ao salvar.
  const [isOpen, setOpen] = useState(open);
  return (
    <details
      className={styles.reason}
      open={isOpen}
      onToggle={(event) => setOpen((event.currentTarget as HTMLDetailsElement).open)}
    >
      <summary>{batches.length > 0 ? "Corrigir lotes" : "Informar lotes"}</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="itemId" value={itemId} />
        <input type="hidden" name="invoiceId" value={invoiceId} />
        {rows.map((row, index) => (
          <fieldset key={row.key} className={styles.inline}>
            <legend className={styles.hint}>Lote {index + 1}</legend>
            <label>
              Número
              <input name="number" defaultValue={row.number} maxLength={20} size={12} />
            </label>
            <label>
              Quantidade ({unit})
              <input name="quantity" defaultValue={String(row.quantity)} inputMode="decimal" onBlur={formatDecimalOnBlur(QUANTITY)} size={8} />
            </label>
            <label>
              Validade
              <input name="expiresOn" type="date" defaultValue={row.expiresOn} />
            </label>
            <label>
              Fabricação
              <input name="manufacturedOn" type="date" defaultValue={row.manufacturedOn ?? ""} />
            </label>
            {rows.length > 1 && (
              <button type="button" onClick={() => setRows(rows.filter((other) => other.key !== row.key))}>
                Remover lote {index + 1}
              </button>
            )}
          </fieldset>
        ))}
        <p className={styles.hint}>
          A quantidade é na unidade da nota ({unit}). Os lotes que vieram no XML ficam guardados.
        </p>
        <div className={styles.inline}>
          <button
            type="button"
            onClick={() => {
              setRows([...rows, { key: nextKey, number: "", quantity: "", manufacturedOn: null, expiresOn: "" }]);
              setNextKey(nextKey + 1);
            }}
          >
            Acrescentar lote
          </button>
          <button type="submit" disabled={pending}>
            Salvar lotes
          </button>
        </div>
        <Notice state={state} />
      </form>
    </details>
  );
}

/** Liberação do custo acima da tolerância: a própria senha e o motivo. */
export function ReleaseCostForm({ itemId, invoiceId }: { itemId: string; invoiceId: string }) {
  const [state, action, pending] = useActionState<ItemFormState, FormData>(releaseItemCost, {});
  return (
    <details className={styles.reason}>
      <summary>Liberar este custo</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="itemId" value={itemId} />
        <input type="hidden" name="invoiceId" value={invoiceId} />
        <label>
          Motivo
          <ReasonInput place="purchase.cost_release" required size={40} />
        </label>
        <label>
          Sua senha
          <input name="password" type="password" required autoComplete="current-password" maxLength={200} />
        </label>
        <p className={styles.hint}>A liberação vale só para este produto e este custo, e fica registrada com o seu nome.</p>
        <div>
          <button type="submit" disabled={pending}>
            Liberar custo
          </button>
        </div>
        <Notice state={state} />
      </form>
    </details>
  );
}

export interface SummaryRow {
  id: string;
  branch_name: string;
  emitter_document: string;
  emitter_name: string;
  issued_at: string;
  total: string;
  situation: number;
  awareness_at: string | null;
  awareness_by_name: string | null;
  can_manage: boolean;
  awareness_auto: boolean;
  awareness_message: string | null;
  awareness_unreachable: boolean;
  /** Por que a ciência automática não vale para a nota: old (mais de 10 dias) ou attempts (3 recusas). */
  awareness_blocker: "old" | "attempts" | null;
  last_query_at: string | null;
  last_query_message: string | null;
  /** Tirada da lista por alguém; quem, quando e por quê. */
  dismissed: boolean;
  dismissed_at: string | null;
  dismissed_by_name: string | null;
  dismiss_reason: string | null;
}

const moneyOf = (value: string) => Number(value).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });
const dayOf = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const timeOf = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

/**
 * Notas que a Sefaz mostrou e ainda não chegaram completas. A ciência é uma manifestação oficial
 * em nome da empresa: na tela, só por clique, uma nota de cada vez, mesmo quando várias são marcadas.
 * A filial que ligou a ciência automática (Fiscal > Download de notas) recebe a ciência pela rotina.
 */
export function AwarenessList({ rows: allRows }: { rows: SummaryRow[] }) {
  const rows = allRows.filter((row) => !row.dismissed);
  const [selected, setSelected] = useState<string[]>([]);
  const [busy, setBusy] = useState(false);
  const [results, setResults] = useState<Record<string, ApiError | "ok">>({});
  const [dismissing, setDismissing] = useState<SummaryRow[] | null>(null);
  const [notice, setNotice] = useState("");
  const manageable = rows.filter((row) => row.can_manage);
  const pendingRows = manageable.filter((row) => row.situation === 1 && !row.awareness_at);
  // Só o que ainda está na lista: a marcada que saiu dela não conta. A ciência vale para parte das marcadas.
  const marked = manageable.filter((row) => selected.includes(row.id));
  const toSend = marked.filter((row) => pendingRows.includes(row));
  const dismissed = (text: string) => {
    setDismissing(null);
    setSelected([]);
    setNotice(text);
  };

  async function send(ids: string[]) {
    setBusy(true);
    setNotice("");
    const done: Record<string, ApiError | "ok"> = { ...results };
    for (const id of ids) {
      const result = await giveAwareness(id);
      done[id] = result.error ?? "ok";
      setResults({ ...done });
    }
    setSelected([]);
    setBusy(false);
    await refreshSummaries();
  }

  return (
    <div className={styles.stack}>
      <p role="status">{notice}</p>
      {rows.length === 0 && <p className={styles.hint}>Nenhuma nota aguardando ciência.</p>}
      {rows.length > 0 && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>
                  <span className={styles.hint}>Marcar</span>
                </th>
                <th>Emitente</th>
                <th>Filial</th>
                <th>Emissão</th>
                <th>Valor</th>
                <th>Situação</th>
              </tr>
            </thead>
            <tbody>
              {rows.map((row) => {
                const canSend = pendingRows.includes(row);
                const result = results[row.id];
                return (
                  <tr key={row.id}>
                    <td>
                      {row.can_manage && (
                        <input
                          type="checkbox"
                          aria-label={`Marcar a nota de ${row.emitter_name}`}
                          checked={selected.includes(row.id)}
                          onChange={(event) =>
                            setSelected(event.target.checked ? [...selected, row.id] : selected.filter((id) => id !== row.id))
                          }
                        />
                      )}
                    </td>
                    <td>
                      {row.emitter_name}
                      <small className={styles.hint}> {row.emitter_document}</small>
                    </td>
                    <td>{row.branch_name}</td>
                    <td>{dayOf(row.issued_at)}</td>
                    <td>{moneyOf(row.total)}</td>
                    <td>
                      {row.situation === 3 && <span className={styles.warning}>Cancelada pelo emitente</span>}
                      {row.situation === 2 && <span className={styles.warning}>Denegada pela Sefaz</span>}
                      {row.situation === 1 && row.awareness_at && (
                        <span>
                          Ciência dada {row.awareness_auto ? "pelo sistema" : `por ${row.awareness_by_name ?? "usuário"}`} em{" "}
                          {dayOf(row.awareness_at)}.{" "}
                          {row.last_query_message
                            ? `Última resposta da Sefaz${row.last_query_at ? ` (${timeOf(row.last_query_at)})` : ""}: ${row.last_query_message} O sistema consulta de novo a cada 10 minutos.`
                            : "O XML completo chega em alguns minutos."}
                        </span>
                      )}
                      {row.situation === 1 && !row.awareness_at && row.awareness_message && (
                        <span className={styles.warning}>
                          {row.awareness_unreachable
                            ? "A ciência automática não conseguiu falar com a Sefaz e tenta de novo em até uma hora: "
                            : "A Sefaz recusou a ciência automática: "}
                          {row.awareness_message}{" "}
                        </span>
                      )}
                      {row.awareness_blocker === "attempts" && (
                        <span className={styles.hint}>Depois de 3 recusas o sistema parou de tentar. </span>
                      )}
                      {row.awareness_blocker === "old" && (
                        <span className={styles.hint}>
                          Nota emitida há mais de 10 dias: a ciência automática não vale para ela. Dê a ciência pelo botão.{" "}
                        </span>
                      )}
                      {canSend && (
                        <button type="button" disabled={busy} onClick={() => void send([row.id])}>
                          Dar ciência
                        </button>
                      )}{" "}
                      {row.can_manage && (
                        <button
                          type="button"
                          disabled={busy}
                          aria-label={`Tirar da lista a nota de ${row.emitter_name}`}
                          onClick={() => setDismissing([row])}
                        >
                          Tirar da lista
                        </button>
                      )}
                      {result && result !== "ok" && <ErrorNotice error={result} />}
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
      )}
      {manageable.length > 1 && (
        <div className={styles.inline}>
          <button type="button" disabled={busy || toSend.length === 0} onClick={() => void send(toSend.map((row) => row.id))}>
            {busy ? "Enviando..." : `Dar ciência nas marcadas (${toSend.length})`}
          </button>
          <button type="button" disabled={busy || marked.length === 0} onClick={() => setDismissing(marked)}>
            Tirar as marcadas da lista ({marked.length})
          </button>
          <button type="button" disabled={busy} onClick={() => setSelected(manageable.map((row) => row.id))}>
            Marcar todas
          </button>
        </div>
      )}
      <p className={styles.hint}>
        A ciência da operação informa à Sefaz, em nome da empresa, que a filial sabe da nota. Ela não confirma o
        recebimento da mercadoria, e é o que libera o XML completo para o download.
      </p>
      <DismissedSummaries rows={allRows.filter((row) => row.dismissed)} />
      {dismissing && <SummaryDismissDialog rows={dismissing} onClose={() => setDismissing(null)} onDone={dismissed} />}
    </div>
  );
}
