"use client";

import Link from "next/link";
import { type ReactNode, useEffect, useMemo, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import cards from "../notas/entrada.module.css";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { adjustFields, type BatchState, deleteTitles, editTitle, type PayableState, payTitles, type TitlePatch } from "./actions";
import { amountText } from "./due-ranges";
import { brl, dateText, METHOD_LABELS, type PayableRow, type PayableTotals, STATUS_LABELS } from "./format";
import own from "./sheet.module.css";
import { AdjustmentList, EditList, PayForm, PaymentList } from "./ui";

const money = (value: number) => value.toFixed(2).replace(".", ",");
const titleName = (row: PayableRow) => `título ${row.number ?? row.line} de ${row.supplier_name}`;
const canPay = (row: PayableRow) => row.can_pay && row.status !== "paid";
/** Marca-se o que dá para baixar ou excluir. */
const canSelect = (row: PayableRow) => canPay(row) || row.can_delete;

/**
 * Célula editável: clique (ou Enter) abre o campo; Enter ou sair do campo grava, Esc desiste. O
 * erro da gravação aparece embaixo do campo, que continua aberto. Com `always`, o campo fica sempre
 * à vista (desconto, acréscimo e taxa de boleto), sem o clique para abrir.
 */
function EditCell({
  label,
  shown,
  initial,
  kind,
  always = false,
  onSave,
}: {
  label: string;
  shown: ReactNode;
  initial: string;
  kind: "date" | "text" | "money";
  always?: boolean;
  onSave: (value: string) => Promise<PayableState>;
}) {
  const [editing, setEditing] = useState(always);
  const [value, setValue] = useState(initial);
  const [error, setError] = useState<ApiError | null>(null);
  // Valor que a gravação recusou: sair do campo não tenta de novo com o mesmo.
  const [refused, setRefused] = useState<string | null>(null);
  const [pending, start] = useTransition();
  const same = (text: string) => (kind === "money" ? amountText(text) === amountText(initial) || Number(amountText(text)) === Number(amountText(initial)) : text.trim() === initial);
  const close = () => {
    setEditing(always);
    if (always) setValue(initial);
    setError(null);
    setRefused(null);
  };
  const commit = () => {
    if (pending) return;
    if (same(value)) return close();
    if (value === refused) return;
    start(async () => {
      const result = await onSave(value);
      if (result.error) {
        setError(result.error);
        setRefused(value);
      } else close();
    });
  };
  if (!editing) {
    return (
      <button
        type="button"
        className={own.cell}
        title="Clique para alterar"
        aria-label={`Alterar ${label}`}
        onClick={() => {
          setValue(initial);
          setEditing(true);
        }}
      >
        {shown}
      </button>
    );
  }
  return (
    <>
      <input
        className={own.cellInput}
        data-kind={kind}
        type={kind === "date" ? "date" : "text"}
        inputMode={kind === "money" ? "decimal" : undefined}
        maxLength={kind === "text" ? 60 : undefined}
        aria-label={label}
        autoFocus={!always}
        placeholder={always ? "0,00" : undefined}
        disabled={pending}
        value={value}
        onChange={(event) => setValue(event.target.value)}
        onFocus={(event) => kind !== "date" && event.target.select()}
        onBlur={commit}
        onKeyDown={(event) => {
          if (event.key === "Enter") {
            event.preventDefault();
            commit();
          }
          if (event.key === "Escape") close();
        }}
      />
      {error && (
        <small className={own.cellError} role="alert">
          {error.message} {error.action} (código {error.code})
        </small>
      )}
    </>
  );
}

/** Mudar o valor do título de uma nota: o valor novo e o motivo, que fica no histórico. */
function AmountDialog({ row, onClose }: { row: PayableRow; onClose: () => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [error, setError] = useState<ApiError | null>(null);
  const [pending, start] = useTransition();
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog
      ref={dialog}
      className={cards.dialog}
      aria-labelledby="valor-titulo"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form
        className={cards.dialogBody}
        onSubmit={(event) => {
          event.preventDefault();
          const form = new FormData(event.currentTarget);
          start(async () => {
            const result = await editTitle(row.id, { amount: amountText(String(form.get("amount") ?? "")), reason: String(form.get("reason") ?? "").trim() });
            if (result.error) setError(result.error);
            else dialog.current?.close();
          });
        }}
      >
        <h2 id="valor-titulo">Mudar o valor do título</h2>
        <p>
          <strong>{titleName(row)}</strong>, nota {row.invoice_number}/{row.invoice_series}. Valor de hoje: {brl(row.amount)}.
        </p>
        <label>
          Valor novo
          <input name="amount" inputMode="decimal" defaultValue={money(row.amount)} required autoFocus />
        </label>
        <label>
          Motivo
          <input name="reason" required minLength={5} maxLength={300} />
        </label>
        <p className={cards.dialogHint}>O valor deixa de ser o da nota. A mudança fica no histórico do título, com o motivo e quem fez.</p>
        {error && <ErrorNotice error={error} />}
        <div className={cards.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button type="submit" disabled={pending}>
            {pending ? "Gravando..." : "Gravar"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

/** Baixa dos títulos marcados, pelo saldo de cada um. */
function BatchDialog({ rows, today, onClose, onDone }: { rows: PayableRow[]; today: string; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [state, setState] = useState<BatchState>({});
  const [pending, start] = useTransition();
  const total = rows.reduce((sum, row) => sum + row.balance, 0);
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog
      ref={dialog}
      className={cards.dialog}
      aria-labelledby="baixa-varios"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form
        className={cards.dialogBody}
        onSubmit={(event) => {
          event.preventDefault();
          const form = new FormData(event.currentTarget);
          start(async () => {
            const result = await payTitles(
              rows.map((row) => row.id),
              { paidOn: String(form.get("paidOn") ?? ""), method: String(form.get("method") ?? ""), note: String(form.get("note") ?? "") },
            );
            if (result.done) onDone(result.done);
            else setState(result);
          });
        }}
      >
        <h2 id="baixa-varios">Dar baixa nos selecionados</h2>
        <p>
          <strong>
            {rows.length} {rows.length === 1 ? "título" : "títulos"}
          </strong>
          , {brl(total)} no total. Cada título é baixado pelo saldo inteiro, sem juros e sem desconto na baixa.
        </p>
        <label>
          Pago em
          <input type="date" name="paidOn" defaultValue={today} max={today} required />
        </label>
        <label>
          Forma
          <select name="method" defaultValue="boleto">
            {Object.entries(METHOD_LABELS).map(([value, label]) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Observação (opcional)
          <input name="note" maxLength={300} />
        </label>
        {state.error && <ErrorNotice error={state.error} />}
        {state.failed && (
          <div role="alert">
            <p className={styles.warning}>Nenhum título foi baixado. Resolva os títulos abaixo (ou desmarque) e tente de novo:</p>
            <ul className={own.failed}>
              {state.failed.map((item) => {
                const row = rows.find((candidate) => candidate.id === item.id);
                return (
                  <li key={item.id}>
                    {row ? `${titleName(row)}, vencimento ${dateText(row.due_date)}` : "Título"}: {item.message} {item.action} (código {item.code})
                  </li>
                );
              })}
            </ul>
          </div>
        )}
        <div className={cards.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button type="submit" disabled={pending}>
            {pending ? "Baixando..." : "Confirmar a baixa"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

/** Exclusão dos títulos marcados, com o motivo. */
function DeleteDialog({ rows, onClose, onDone }: { rows: PayableRow[]; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [state, setState] = useState<BatchState>({});
  const [pending, start] = useTransition();
  const total = rows.reduce((sum, row) => sum + row.balance, 0);
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog
      ref={dialog}
      className={cards.dialog}
      aria-labelledby="excluir-varios"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form
        className={cards.dialogBody}
        onSubmit={(event) => {
          event.preventDefault();
          const form = new FormData(event.currentTarget);
          start(async () => {
            const result = await deleteTitles(
              rows.map((row) => row.id),
              String(form.get("reason") ?? ""),
            );
            if (result.done) onDone(result.done);
            else setState(result);
          });
        }}
      >
        <h2 id="excluir-varios">Excluir os selecionados</h2>
        <p>
          <strong>
            {rows.length} {rows.length === 1 ? "título" : "títulos"}
          </strong>
          , {brl(total)} no total. Eles saem do contas a pagar e das somas; a ligação com a nota de entrada e o motivo ficam guardados.
        </p>
        <label>
          Motivo
          <input name="reason" required minLength={5} maxLength={300} />
        </label>
        {state.error && <ErrorNotice error={state.error} />}
        {state.failed && (
          <div role="alert">
            <p className={styles.warning}>Nenhum título foi excluído. Resolva os títulos abaixo (ou desmarque) e tente de novo:</p>
            <ul className={own.failed}>
              {state.failed.map((item) => {
                const row = rows.find((candidate) => candidate.id === item.id);
                return (
                  <li key={item.id}>
                    {row ? `${titleName(row)}, vencimento ${dateText(row.due_date)}` : "Título"}: {item.message} {item.action} (código {item.code})
                  </li>
                );
              })}
            </ul>
          </div>
        )}
        <div className={cards.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button type="submit" disabled={pending}>
            {pending ? "Excluindo..." : "Excluir"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

export interface SheetLinks {
  overdue: string;
  today: string;
  week: string;
  open: string;
}

/** Cards de soma e a planilha dos títulos, com edição na linha e a baixa de vários. */
export function PayableSheet({
  rows,
  totals,
  today,
  userId,
  links,
  active,
  resetKey,
}: {
  rows: PayableRow[];
  totals: PayableTotals;
  today: string;
  userId: string;
  links: SheetLinks;
  /** Card que corresponde ao filtro de agora. */
  active: keyof SheetLinks | null;
  resetKey: string;
}) {
  const [picked, setPicked] = useState<ReadonlySet<string>>(new Set());
  const [batch, setBatch] = useState(false);
  const [removing, setRemoving] = useState(false);
  const [amountOf, setAmountOf] = useState<PayableRow | null>(null);
  const [notice, setNotice] = useState("");
  // Só vale o que continua na lista e ainda pode ser baixado (a lista muda depois de uma baixa).
  const pickedRows = useMemo(() => rows.filter((row) => picked.has(row.id) && canSelect(row)), [rows, picked]);
  const selected = useMemo(() => new Set(pickedRows.map((row) => row.id)), [pickedRows]);
  const pickedTotal = pickedRows.reduce((sum, row) => sum + row.balance, 0);
  const payRows = useMemo(() => pickedRows.filter(canPay), [pickedRows]);
  const deleteRows = useMemo(() => pickedRows.filter((row) => row.can_delete), [pickedRows]);

  const columns = useMemo<DataTableColumn<PayableRow>[]>(() => {
    const save = (row: PayableRow, patch: (value: string) => TitlePatch) => (value: string) => editTitle(row.id, patch(value));
    // Desconto, acréscimo e taxa de boleto: campo sempre à vista, para quem altera o título ou só ajusta.
    const moneyCell = (row: PayableRow, field: "discount" | "surcharge" | "bankFee", label: string, value: number) =>
      (row.can_edit || row.can_adjust) && row.paid === 0 && row.status === "open" ? (
        <EditCell
          key={`${row.id}:${field}:${value}`}
          label={`${label} do ${titleName(row)}`}
          kind="money"
          always
          initial={value > 0 ? money(value) : ""}
          shown={null}
          onSave={(text) => {
            const typed = text.trim() === "" ? "0" : amountText(text);
            if (row.can_edit) return editTitle(row.id, { [field]: typed });
            const current = { discount: String(row.discount), surcharge: String(row.surcharge), bankFee: String(row.bank_fee) };
            return adjustFields(row.id, { ...current, [field]: typed });
          }}
        />
      ) : value > 0 ? (
        brl(value)
      ) : (
        "—"
      );
    return [
      {
        id: "due_date",
        label: "Vencimento",
        text: (row) => dateText(row.due_date),
        sort: (row) => row.due_date,
        render: (row) => (
          <>
            {row.can_edit ? (
              <EditCell
                label={`vencimento do ${titleName(row)}`}
                kind="date"
                initial={row.due_date}
                shown={dateText(row.due_date)}
                onSave={save(row, (value) => ({ dueDate: value }))}
              />
            ) : (
              dateText(row.due_date)
            )}
            {row.overdue && <small className={styles.warning}> vencido</small>}
          </>
        ),
      },
      { id: "supplier", label: "Fornecedor", text: (row) => row.supplier_name, sort: (row) => row.supplier_name },
      { id: "branch", label: "Filial", text: (row) => row.branch_name, sort: (row) => row.branch_name },
      {
        id: "origin",
        label: "Origem",
        text: (row) =>
          row.expense_id ? `Despesa: ${row.expense_type ?? ""} ${row.expense_description ?? ""}`.trim() : `Nota ${row.invoice_number}/${row.invoice_series}`,
        sort: (row) => (row.expense_id ? `D ${row.expense_type ?? ""}` : `N ${String(row.invoice_number ?? 0).padStart(12, "0")}`),
        render: (row) =>
          row.expense_id ? (
            <>
              <Link href={`/despesas?mes=${(row.expense_competence ?? "").slice(0, 7)}`}>
                Despesa: {row.expense_type}
                {row.expense_description && ` (${row.expense_description})`}
              </Link>
              {row.expense_amount_pending && <small className={styles.warning}> valor a confirmar</small>}
            </>
          ) : (
            <Link href={`/notas/${row.invoice_id}?aba=pagar`}>
              Nota {row.invoice_number}/{row.invoice_series}
            </Link>
          ),
      },
      {
        id: "number",
        label: "Nº do documento",
        text: (row) => row.number ?? String(row.line),
        sort: (row) => row.number ?? String(row.line),
        render: (row) =>
          row.can_edit ? (
            <EditCell
              label={`número do ${titleName(row)}`}
              kind="text"
              initial={row.number ?? ""}
              shown={row.number ?? <span className={styles.hint}>parcela {row.line}</span>}
              onSave={save(row, (value) => ({ number: value.trim() || null }))}
            />
          ) : (
            (row.number ?? `parcela ${row.line}`)
          ),
      },
      {
        id: "amount",
        label: "Valor",
        numeric: true,
        text: (row) => brl(row.amount),
        sort: (row) => row.amount,
        render: (row) =>
          row.can_edit && !row.expense_id && row.paid === 0 && row.status === "open" ? (
            <button type="button" className={own.cell} title="Clique para alterar (pede o motivo)" aria-label={`Alterar valor do ${titleName(row)}`} onClick={() => setAmountOf(row)}>
              {brl(row.amount)}
            </button>
          ) : (
            <span title={row.can_edit && row.expense_id ? "O valor do título de despesa muda na despesa." : undefined}>{brl(row.amount)}</span>
          ),
      },
      {
        id: "discount",
        label: "Desconto",
        numeric: true,
        text: (row) => (row.discount > 0 ? brl(row.discount) : ""),
        sort: (row) => row.discount,
        render: (row) => moneyCell(row, "discount", "desconto", row.discount),
      },
      {
        id: "surcharge",
        label: "Acréscimo",
        numeric: true,
        text: (row) => (row.surcharge > 0 ? brl(row.surcharge) : ""),
        sort: (row) => row.surcharge,
        render: (row) => moneyCell(row, "surcharge", "acréscimo", row.surcharge),
      },
      {
        id: "bank_fee",
        label: "Taxa de boleto",
        numeric: true,
        text: (row) => (row.bank_fee > 0 ? brl(row.bank_fee) : ""),
        sort: (row) => row.bank_fee,
        render: (row) => moneyCell(row, "bankFee", "taxa de boleto", row.bank_fee),
      },
      { id: "amount_due", label: "A pagar", numeric: true, text: (row) => brl(row.amount_due), sort: (row) => row.amount_due },
      { id: "paid", label: "Pago", numeric: true, text: (row) => (row.paid > 0 ? brl(row.paid) : ""), sort: (row) => row.paid },
      { id: "balance", label: "Saldo", numeric: true, text: (row) => brl(row.balance), sort: (row) => row.balance },
      {
        id: "status",
        label: "Situação",
        text: (row) => (row.overdue ? `${STATUS_LABELS[row.status]} vencido` : STATUS_LABELS[row.status]),
        sort: (row) => STATUS_LABELS[row.status],
        render: (row) => (
          <span className={`${styles.badge} ${row.status === "paid" ? styles.active : row.overdue ? styles.revoked : styles.pending}`}>{STATUS_LABELS[row.status]}</span>
        ),
      },
      { id: "paid_at", label: "Pago em", hidden: true, text: (row) => (row.paid_at ? dateText(row.paid_at) : ""), sort: (row) => row.paid_at ?? "" },
      {
        id: "history",
        label: "Baixas e histórico",
        text: () => "",
        sort: (row) => row.payments.length + row.adjustments.length + row.edits.length,
        render: (row) => (
          <>
            <details>
              <summary>{row.payments.length > 0 ? `Baixas (${row.payments.length})` : canPay(row) ? "Dar baixa" : "Baixas"}</summary>
              <PaymentList row={row} />
              {canPay(row) && <PayForm row={row} today={today} />}
            </details>
            {row.adjustments.length + row.edits.length > 0 && (
              <details>
                <summary>Alterações ({row.adjustments.length + row.edits.length})</summary>
                <EditList row={row} />
                <AdjustmentList row={row} />
              </details>
            )}
          </>
        ),
      },
    ];
  }, [today]);

  const card = (id: keyof SheetLinks, label: string, sum: { count: number; amount: number }, tone?: "danger") => (
    <Link href={links[id]} className={`${cards.card} ${own.card} ${own.cardLink}`} aria-current={active === id ? "true" : undefined} data-tone={sum.count > 0 ? tone : undefined}>
      <span className={cards.label}>{label}</span>
      <span className={own.amount}>{brl(sum.amount)}</span>
      <span className={cards.foot}>
        {sum.count} {sum.count === 1 ? "título" : "títulos"}
      </span>
    </Link>
  );

  return (
    <>
      <section className={cards.cards} aria-label="Somas">
        {card("overdue", "Vencido", totals.overdue, "danger")}
        {card("today", "Vence hoje", totals.today)}
        {card("week", "Vence esta semana", totals.week)}
        {card("open", "Total em aberto", totals.open)}
        <div className={`${cards.card} ${own.card} ${own.cardStatic}`} aria-live="polite">
          <span className={cards.label}>Selecionado</span>
          <span className={own.amount}>{brl(pickedTotal)}</span>
          <span className={cards.foot}>
            {pickedRows.length} {pickedRows.length === 1 ? "título marcado" : "títulos marcados"}
          </span>
        </div>
      </section>
      {notice && (
        <p className={styles.success} role="status">
          {notice}
        </p>
      )}
      {amountOf && <AmountDialog key={amountOf.id} row={amountOf} onClose={() => setAmountOf(null)} />}
      {batch && (
        <BatchDialog
          rows={payRows}
          today={today}
          onClose={() => setBatch(false)}
          onDone={(text) => {
            setBatch(false);
            setPicked(new Set());
            setNotice(text);
          }}
        />
      )}
      {removing && (
        <DeleteDialog
          rows={deleteRows}
          onClose={() => setRemoving(false)}
          onDone={(text) => {
            setRemoving(false);
            setPicked(new Set());
            setNotice(text);
          }}
        />
      )}
      <DataTable
        rows={rows}
        columns={columns}
        storageKey={`suri.tabela.contas-a-pagar.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "due_date", desc: false }}
        resetKey={resetKey}
        itemLabel={["título", "títulos"]}
        emptyText="Nenhum título com estes filtros."
        rowTone={(row) => (row.overdue ? "warning" : undefined)}
        selection={{ selected, onChange: setPicked, canSelect, label: titleName }}
        actions={
          rows.some(canSelect) ? (
            <>
              {rows.some(canPay) && (
                <button
                  type="button"
                  disabled={payRows.length === 0}
                  title={payRows.length === 0 ? "Marque os títulos na primeira coluna." : undefined}
                  onClick={() => {
                    setNotice("");
                    setBatch(true);
                  }}
                >
                  Dar baixa nos selecionados{payRows.length > 0 && ` (${payRows.length})`}
                </button>
              )}
              {rows.some((row) => row.can_delete) && (
                <button
                  type="button"
                  disabled={deleteRows.length === 0}
                  title={deleteRows.length === 0 ? "Marque títulos em aberto, sem baixa, de nota de compra." : undefined}
                  onClick={() => {
                    setNotice("");
                    setRemoving(true);
                  }}
                >
                  Excluir selecionados{deleteRows.length > 0 && ` (${deleteRows.length})`}
                </button>
              )}
            </>
          ) : undefined
        }
      />
    </>
  );
}
