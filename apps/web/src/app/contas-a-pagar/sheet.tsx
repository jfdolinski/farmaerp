"use client";

import Link from "next/link";
import { type ReactNode, useEffect, useMemo, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import cards from "../notas/entrada.module.css";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import {
  adjustFields,
  type BatchState,
  deleteTitles,
  editTitle,
  mergeTitles,
  type PayableState,
  payTitles,
  readPaymentCode,
  splitTitle,
  type TitlePatch,
  unmergeTitle,
} from "./actions";
import { amountText } from "./due-ranges";
import { brl, dateText, METHOD_LABELS, type PayableRow, type PayableTotals, STATUS_LABELS, termsText } from "./format";
import { CopyCode } from "./copy-code";
import { mismatchText, shortLine, usedText } from "./payment-code";
import own from "./sheet.module.css";
import { AdjustmentList, EditList, PayForm, PaymentList } from "./ui";
import { ReasonInput } from "../shell/reason-input";

const money = (value: number) => value.toFixed(2).replace(".", ",");
const titleName = (row: PayableRow) => `título ${row.number ?? row.line} de ${row.supplier_name}`;
const canPay = (row: PayableRow) => row.can_pay && row.status !== "paid";
/** Marca-se o que dá para baixar, excluir ou mesclar. */
const canSelect = (row: PayableRow) => canPay(row) || row.can_delete || row.can_merge;
const noteText = (note: { invoice_number: number | null; invoice_series: number | null }) => `${note.invoice_number}/${note.invoice_series}`;
/** De onde o título vem, em texto: a despesa, a nota ou as notas do boleto mesclado. */
function originText(row: PayableRow): string {
  if (row.expense_id) return `Despesa: ${row.expense_type ?? ""} ${row.expense_description ?? ""}`.trim();
  if (row.is_merge) {
    const notes = [...new Set(row.merged_from.filter((title) => title.invoice_id).map(noteText))];
    return notes.length > 0 ? `Mescla das notas ${notes.join(", ")}` : `Mescla de ${row.merged_from.length} títulos`;
  }
  if (row.is_import) return "Importado de outro sistema";
  return `Nota ${noteText(row)}`;
}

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
  kind: "date" | "text" | "money" | "code";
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
        inputMode={kind === "money" ? "decimal" : kind === "code" ? "numeric" : undefined}
        maxLength={kind === "text" ? 60 : kind === "code" ? 80 : undefined}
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
          <strong>{titleName(row)}</strong>, {originText(row)}. Valor de hoje: {brl(row.amount)}.
        </p>
        <label>
          Valor novo
          <input name="amount" inputMode="decimal" defaultValue={money(row.amount)} required autoFocus />
        </label>
        <label>
          Motivo
          <ReasonInput place="payable.change" required />
        </label>
        <p className={cards.dialogHint}>O valor deixa de ser o {row.is_import ? "do arquivo importado" : "da nota"}. A mudança fica no histórico do título, com o motivo e quem fez.</p>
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
          <ReasonInput place="payable.delete" required />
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

/** Mescla dos títulos marcados num boleto só: mesmo fornecedor e mesma filial. */
function MergeDialog({ rows, onClose, onDone }: { rows: PayableRow[]; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [error, setError] = useState<ApiError | null>(null);
  const [pending, start] = useTransition();
  const total = rows.reduce((sum, row) => sum + row.balance, 0);
  const mixed = rows.some((row) => row.supplier_id !== rows[0].supplier_id || row.branch_id !== rows[0].branch_id);
  const firstDue = rows.reduce((least, row) => (row.due_date < least ? row.due_date : least), rows[0].due_date);
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog
      ref={dialog}
      className={cards.dialog}
      aria-labelledby="mesclar-varios"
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
            const result = await mergeTitles(
              rows.map((row) => row.id),
              { dueDate: String(form.get("dueDate") ?? ""), number: String(form.get("number") ?? "") },
            );
            if (result.done) onDone(result.done);
            else if (result.error) setError(result.error);
          });
        }}
      >
        <h2 id="mesclar-varios">Mesclar os selecionados</h2>
        <p>
          <strong>{rows.length} títulos</strong> de {rows[0].supplier_name} viram um boleto só de <strong>{brl(total)}</strong> (valores, descontos, acréscimos e taxas somados).
        </p>
        <ul className={own.parts}>
          {rows.map((row) => (
            <li key={row.id}>
              {originText(row)}, {row.number ?? `parcela ${row.line}`}, vencimento {dateText(row.due_date)}: {brl(row.balance)}
            </li>
          ))}
        </ul>
        {mixed && (
          <p className={styles.warning} role="alert">
            Só dá para mesclar títulos do mesmo fornecedor e da mesma filial. Desmarque os que são de outro.
          </p>
        )}
        <label>
          Vencimento do boleto
          <input type="date" name="dueDate" defaultValue={firstDue} required />
        </label>
        <label>
          Nº do boleto (opcional)
          <input name="number" maxLength={60} autoFocus />
        </label>
        <p className={cards.dialogHint}>Cada título continua ligado à nota de entrada dele. A mescla pode ser desfeita enquanto o boleto não tiver baixa.</p>
        {error && <ErrorNotice error={error} />}
        <div className={cards.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button type="submit" disabled={pending || mixed}>
            {pending ? "Mesclando..." : "Mesclar"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

/** Desfazer a mescla: o boleto sai e os títulos originais voltam. */
function UnmergeDialog({ row, onClose, onDone }: { row: PayableRow; onClose: () => void; onDone: (notice: string) => void }) {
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
      aria-labelledby="desfazer-mescla"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <div className={cards.dialogBody}>
        <h2 id="desfazer-mescla">Desfazer a mescla</h2>
        <p>
          O boleto de <strong>{brl(row.amount)}</strong> de {row.supplier_name} sai e os {row.merged_from.length} títulos originais voltam ao contas a pagar, cada um com o
          valor e o vencimento que tinha.
        </p>
        {error && <ErrorNotice error={error} />}
        <div className={cards.dialogActions}>
          <button type="button" autoFocus onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button
            type="button"
            disabled={pending}
            onClick={() =>
              start(async () => {
                const result = await unmergeTitle(row.id);
                if (result.done) onDone(result.done);
                else if (result.error) setError(result.error);
              })
            }
          >
            {pending ? "Desfazendo..." : "Desfazer a mescla"}
          </button>
        </div>
      </div>
    </dialog>
  );
}

interface Part {
  amount: string;
  dueDate: string;
  number: string;
}

const cents = (text: string) => Math.round(Number(amountText(text)) * 100);

/** O mesmo dia, meses à frente (dia 31 num mês de 30 vira o último dia do mês). */
function monthsAfter(iso: string, months: number): string {
  const [year, month, day] = iso.split("-").map(Number);
  const first = new Date(Date.UTC(year, month - 1 + months, 1));
  const last = new Date(Date.UTC(first.getUTCFullYear(), first.getUTCMonth() + 1, 0)).getUTCDate();
  return `${first.getUTCFullYear()}-${String(first.getUTCMonth() + 1).padStart(2, "0")}-${String(Math.min(day, last)).padStart(2, "0")}`;
}

/** Partes iguais (a diferença de centavos vai na primeira), com um mês entre os vencimentos. */
function equalParts(row: PayableRow, count: number): Part[] {
  const total = Math.round(row.amount * 100);
  const each = Math.floor(total / count);
  return Array.from({ length: count }, (_, index) => ({
    amount: money((index === 0 ? total - each * (count - 1) : each) / 100),
    dueDate: monthsAfter(row.due_date, index),
    number: "",
  }));
}

/** Divisão de um título em partes que somam o valor dele. */
function SplitDialog({ row, onClose, onDone }: { row: PayableRow; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [parts, setParts] = useState<Part[]>(() => equalParts(row, 2));
  const [error, setError] = useState<ApiError | null>(null);
  const [pending, start] = useTransition();
  const sum = parts.reduce((total, part) => total + (cents(part.amount) || 0), 0);
  const left = Math.round(row.amount * 100) - sum;
  const invalid = left !== 0 || parts.some((part) => !(cents(part.amount) > 0) || part.dueDate === "");
  const change = (index: number, patch: Partial<Part>) => setParts((list) => list.map((part, at) => (at === index ? { ...part, ...patch } : part)));
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  return (
    <dialog
      ref={dialog}
      className={cards.dialog}
      aria-labelledby="dividir-titulo"
      onClose={onClose}
      onClick={(event) => {
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form
        className={cards.dialogBody}
        onSubmit={(event) => {
          event.preventDefault();
          start(async () => {
            const result = await splitTitle(
              row.id,
              parts.map((part) => ({ ...part, amount: amountText(part.amount) })),
            );
            if (result.done) onDone(result.done);
            else if (result.error) setError(result.error);
          });
        }}
      >
        <h2 id="dividir-titulo">Dividir o título</h2>
        <p>
          <strong>{titleName(row)}</strong>, {originText(row)}, vencimento {dateText(row.due_date)}: <strong>{brl(row.amount)}</strong>.
        </p>
        <label>
          Em quantas partes
          <input
            type="number"
            min={2}
            max={24}
            value={parts.length}
            onChange={(event) => {
              const count = Math.trunc(Number(event.target.value));
              if (count >= 2 && count <= 24) setParts(equalParts(row, count));
            }}
          />
        </label>
        <table className={own.partTable}>
          <thead>
            <tr>
              <th>Parte</th>
              <th>Valor</th>
              <th>Vencimento</th>
              <th>Nº do documento</th>
            </tr>
          </thead>
          <tbody>
            {parts.map((part, index) => (
              <tr key={index}>
                <td>{index + 1}</td>
                <td>
                  <input aria-label={`Valor da parte ${index + 1}`} inputMode="decimal" value={part.amount} required onChange={(event) => change(index, { amount: event.target.value })} />
                </td>
                <td>
                  <input aria-label={`Vencimento da parte ${index + 1}`} type="date" value={part.dueDate} required onChange={(event) => change(index, { dueDate: event.target.value })} />
                </td>
                <td>
                  <input
                    aria-label={`Número da parte ${index + 1}`}
                    maxLength={60}
                    placeholder={row.number ?? ""}
                    value={part.number}
                    onChange={(event) => change(index, { number: event.target.value })}
                  />
                </td>
              </tr>
            ))}
          </tbody>
        </table>
        <p className={left === 0 ? cards.dialogHint : styles.warning} aria-live="polite">
          {left === 0
            ? `As partes somam ${brl(row.amount)}.`
            : left > 0
              ? `Faltam ${brl(left / 100)} para chegar em ${brl(row.amount)}.`
              : `As partes passam ${brl(-left / 100)} de ${brl(row.amount)}.`}
        </p>
        <p className={cards.dialogHint}>
          As partes ficam {row.expense_id ? "na mesma despesa" : row.is_import ? "no mesmo fornecedor" : "na mesma nota de entrada"}. Desconto, acréscimo e taxa de boleto do título vão para a primeira parte.
        </p>
        {error && <ErrorNotice error={error} />}
        <div className={cards.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Cancelar
          </button>
          <button type="submit" disabled={pending || invalid}>
            {pending ? "Dividindo..." : "Dividir"}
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
  const [merging, setMerging] = useState(false);
  const [splitOf, setSplitOf] = useState<PayableRow | null>(null);
  const [unmergeOf, setUnmergeOf] = useState<PayableRow | null>(null);
  const [notice, setNotice] = useState("");
  // Só vale o que continua na lista e ainda pode ser baixado (a lista muda depois de uma baixa).
  const pickedRows = useMemo(() => rows.filter((row) => picked.has(row.id) && canSelect(row)), [rows, picked]);
  const selected = useMemo(() => new Set(pickedRows.map((row) => row.id)), [pickedRows]);
  const pickedTotal = pickedRows.reduce((sum, row) => sum + row.balance, 0);
  const payRows = useMemo(() => pickedRows.filter(canPay), [pickedRows]);
  const deleteRows = useMemo(() => pickedRows.filter((row) => row.can_delete), [pickedRows]);
  const mergeRows = useMemo(() => pickedRows.filter((row) => row.can_merge), [pickedRows]);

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
        text: originText,
        sort: (row) =>
          row.expense_id ? `D ${row.expense_type ?? ""}` : row.is_merge ? `M ${originText(row)}` : row.is_import ? "I" : `N ${String(row.invoice_number ?? 0).padStart(12, "0")}`,
        render: (row) =>
          row.expense_id ? (
            <>
              <Link href={`/despesas?mes=${row.due_date.slice(0, 7)}`}>
                Despesa: {row.expense_type}
                {row.expense_description && ` (${row.expense_description})`}
              </Link>
              {row.expense_amount_pending && <small className={styles.warning}> valor a confirmar</small>}
            </>
          ) : row.is_merge ? (
            <details>
              <summary>Mescla de {row.merged_from.length} títulos</summary>
              <ul className={`${own.parts} ${own.nowrap}`}>
                {row.merged_from.map((title) => (
                  <li key={title.id}>
                    {title.invoice_id ? <Link href={`/notas/${title.invoice_id}?aba=pagar`}>Nota {noteText(title)}</Link> : "Importado ou mesclado"}
                    : {title.number ?? `parcela ${title.line}`}, {dateText(title.due_date)}, {brl(title.amount)}
                  </li>
                ))}
              </ul>
            </details>
          ) : (
            <>
              {row.is_import ? "Importado" : <Link href={`/notas/${row.invoice_id}?aba=pagar`}>Nota {noteText(row)}</Link>}
              {row.split_from && <small className={styles.hint}> parte de {brl(row.split_from.amount)}</small>}
            </>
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
        id: "barcode",
        label: "Código de barras",
        text: (row) => row.barcode ?? "",
        sort: (row) => row.barcode ?? "",
        render: (row) => {
          const wrong = row.barcode_data && row.status !== "paid" ? mismatchText(row.barcode_data, { amount: row.amount, amountDue: row.amount_due, dueDate: row.due_date }) : null;
          return (
            <>
              <span className={own.code}>
                {row.can_edit ? (
                  <EditCell
                    key={row.barcode ?? ""}
                    label={`código de barras do ${titleName(row)}`}
                    kind="code"
                    initial={row.barcode ?? ""}
                    shown={row.barcode ? <span title={row.barcode}>{shortLine(row.barcode)}</span> : <span className={styles.hint}>incluir</span>}
                    onSave={async (value) => {
                      const result = await editTitle(row.id, { barcode: value.trim() || null });
                      if (result.error?.code !== "FA444") return result;
                      // Repetido: diz em qual título o boleto já está.
                      const read = await readPaymentCode(value);
                      return { error: { ...result.error, message: (read.code && usedText(read.code)) ?? result.error.message } };
                    }}
                  />
                ) : row.barcode ? (
                  <span title={row.barcode}>{shortLine(row.barcode)}</span>
                ) : (
                  "—"
                )}
                {row.barcode && <CopyCode line={row.barcode} title={titleName(row)} />}
              </span>
              {wrong && <small className={styles.warning}>{wrong}</small>}
            </>
          );
        },
      },
      {
        id: "amount",
        label: "Valor",
        numeric: true,
        text: (row) => brl(row.amount),
        sort: (row) => row.amount,
        render: (row) =>
          row.can_edit && !row.expense_id && !row.is_merge && row.paid === 0 && row.status === "open" ? (
            <button type="button" className={own.cell} title="Clique para alterar (pede o motivo)" aria-label={`Alterar valor do ${titleName(row)}`} onClick={() => setAmountOf(row)}>
              {brl(row.amount)}
            </button>
          ) : (
            <span
              title={
                !row.can_edit
                  ? undefined
                  : row.expense_id
                    ? "O valor do título de despesa muda na despesa."
                    : row.is_merge
                      ? "O valor do boleto mesclado é a soma dos títulos: desfaça a mescla para mudar."
                      : undefined
              }
            >
              {brl(row.amount)}
            </span>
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
      {
        id: "terms",
        label: "Combinado",
        text: (row) => termsText(row).join(" "),
        sort: (row) => termsText(row).length,
        render: (row) =>
          termsText(row).length === 0
            ? "—"
            : termsText(row).map((text) => (
                <small key={text} className={styles.warning}>
                  {text}
                </small>
              )),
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
            {(row.can_split || row.can_unmerge) && (
              <div className={own.rowActions}>
                {row.can_split && (
                  <button type="button" aria-label={`Dividir o ${titleName(row)}`} onClick={() => { setNotice(""); setSplitOf(row); }}>
                    Dividir
                  </button>
                )}
                {row.can_unmerge && (
                  <button type="button" aria-label={`Desfazer a mescla do ${titleName(row)}`} onClick={() => { setNotice(""); setUnmergeOf(row); }}>
                    Desfazer mescla
                  </button>
                )}
              </div>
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
      {merging && (
        <MergeDialog
          rows={mergeRows}
          onClose={() => setMerging(false)}
          onDone={(text) => {
            setMerging(false);
            setPicked(new Set());
            setNotice(text);
          }}
        />
      )}
      {splitOf && (
        <SplitDialog
          key={splitOf.id}
          row={splitOf}
          onClose={() => setSplitOf(null)}
          onDone={(text) => {
            setSplitOf(null);
            setNotice(text);
          }}
        />
      )}
      {unmergeOf && (
        <UnmergeDialog
          key={unmergeOf.id}
          row={unmergeOf}
          onClose={() => setUnmergeOf(null)}
          onDone={(text) => {
            setUnmergeOf(null);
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
              {rows.some((row) => row.can_merge) && (
                <button
                  type="button"
                  disabled={mergeRows.length < 2}
                  title={mergeRows.length < 2 ? "Marque dois ou mais títulos em aberto, sem baixa, do mesmo fornecedor e da mesma filial." : undefined}
                  onClick={() => {
                    setNotice("");
                    setMerging(true);
                  }}
                >
                  Mesclar selecionados{mergeRows.length > 1 && ` (${mergeRows.length})`}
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
