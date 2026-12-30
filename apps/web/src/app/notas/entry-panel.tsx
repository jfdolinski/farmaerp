"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useActionState, useEffect, useMemo, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import { discardFromPanel, type ItemFormState } from "./actions";
import { canDiscard, discardTitle } from "./entry-discard";
import { cnpjText } from "../fornecedores/format";
import { DataTable, type DataTableColumn, useStoredValue } from "../shell/data-table";
import styles from "./entrada.module.css";
import { GROUP_MAX, groupProblem, type InvoiceVolumes, keyOf, volumesComparison } from "./checkin-group";
import { ARRIVAL_LABELS, CONFIRMATION_LABELS, dateText, dateTimeText, moneyText, STATUS_LABELS } from "./format";
import { ReasonInput } from "../shell/reason-input";
import { TRUSTED_LABEL } from "./trust";

export interface PanelRow {
  id: string;
  branch_id: string;
  branch_name: string;
  supplier_name: string;
  emitter_cnpj: string;
  emitter_name: string;
  access_key: string;
  series: number;
  number: number;
  issued_at: string;
  authorized_at: string | null;
  protocol_number: string;
  operation_type: number;
  purpose: number;
  environment: number;
  products_total: number;
  discount_total: number;
  freight_total: number;
  insurance_total: number;
  other_total: number;
  ipi_total: number;
  st_total: number;
  invoice_total: number;
  status: string;
  source: string;
  confirmation: string;
  confirmation_required?: boolean;
  cancelled_at: string | null;
  created_at: string;
  item_count: number;
  pending_count: number;
  for_entry: boolean;
  checkin_status: "divergent" | "done" | "accepted" | null;
  /** Recebimento na loja, registrado pelo Suri Equipe (nulo: ainda não foi recebida). */
  receipt: {
    received_at: string;
    received_by_name: string;
    volumes: number;
    branch_id: string;
    branch_name: string;
    /** Volumes que as notas da entrega informam no frete. */
    invoice_volumes?: InvoiceVolumes;
  } | null;
  /** Volumes do frete desta nota (nulo: o XML não informa). */
  volumes?: number | null;
  problems: string[];
  /** Entrada confiável: fornecedor e produtos com 10 entradas seguidas sem alteração. */
  trusted?: boolean;
}

/** "05/12/2026, 14:00 · Ana · 7 volumes · nas notas: 8 (falta 1)" (com a filial, quando não é a da nota). */
export function receiptText(row: Pick<PanelRow, "receipt" | "branch_id">) {
  const receipt = row.receipt;
  if (!receipt) return "";
  const where = receipt.branch_id === row.branch_id ? "" : ` · na ${receipt.branch_name}`;
  const compared = volumesComparison(receipt.volumes, receipt.invoice_volumes);
  return `${dateTimeText(receipt.received_at)} · ${receipt.received_by_name} · ${receipt.volumes} ${receipt.volumes === 1 ? "volume" : "volumes"}${compared ? ` · ${compared}` : ""}${where}`;
}

export interface Panel {
  cards: { for_entry: number; confirmed: number; authorization: number; awaiting_summaries: number };
  problems: Record<string, number>;
  rows: PanelRow[];
}

type CardId = "for_entry" | "confirmed" | "trusted" | "authorization" | "all";

export const PROBLEM_LABELS: Record<string, string> = {
  unlinked: "Produtos não cadastrados",
  unconfirmed: "Sem confirmação da Sefaz",
  mismatch: "XML diferente do autorizado",
  issuer_cancelled: "Cancelada pelo emitente",
  not_postable: "Não é compra",
  checkin_divergent: "Conferência não bateu",
  entry_error: "Entrada com erro",
};

const CHECKIN_LABELS: Record<string, string> = {
  divergent: "Não bateu",
  done: "Feito",
  accepted: "Divergência aceita",
};

const PURPOSES: Record<number, string> = { 1: "Normal", 2: "Complementar", 3: "Ajuste", 4: "Devolução" };

/** As notas de cada card do topo. */
const inCard: Record<CardId, (row: PanelRow) => boolean> = {
  for_entry: (row) => row.for_entry,
  confirmed: (row) => row.for_entry && row.confirmation === "confirmed",
  trusted: (row) => row.for_entry && row.trusted === true,
  authorization: (row) => row.for_entry && row.confirmation !== "confirmed",
  all: () => true,
};

/** Nota sem problema: o próximo passo dela. */
function okText(row: PanelRow) {
  return !row.for_entry ? "Sem problema" : row.checkin_status === "done" ? "Pronta para lançar" : "Pronta para o check-in";
}

const money = (pick: (row: PanelRow) => number) => ({
  sort: (row: PanelRow) => Number(pick(row)),
  text: (row: PanelRow) => moneyText(pick(row)),
  numeric: true,
});

/** Todo o cabeçalho da nota. */
const COLUMNS: DataTableColumn<PanelRow>[] = [
  {
    id: "number",
    label: "Nota",
    sort: (r) => Number(r.number),
    text: (r) => String(r.number),
    numeric: true,
    render: (r) => (
      <Link href={`/notas/${r.id}`} onClick={(event) => event.stopPropagation()}>
        {r.number}
      </Link>
    ),
  },
  { id: "series", label: "Série", sort: (r) => r.series, text: (r) => String(r.series), numeric: true },
  { id: "supplier", label: "Fornecedor", sort: (r) => r.supplier_name, text: (r) => r.supplier_name },
  {
    id: "trusted",
    label: "Entrada confiável",
    sort: (r) => (r.trusted ? 0 : 1),
    text: (r) => (r.trusted ? TRUSTED_LABEL : ""),
    render: (r) =>
      r.trusted ? (
        <span className={styles.tag} data-tone="ok">
          {TRUSTED_LABEL}
        </span>
      ) : null,
  },
  { id: "emitter_cnpj", label: "CNPJ do emitente", sort: (r) => r.emitter_cnpj, text: (r) => cnpjText(r.emitter_cnpj) },
  { id: "emitter_name", label: "Razão social do emitente", sort: (r) => r.emitter_name, text: (r) => r.emitter_name },
  { id: "branch", label: "Filial", sort: (r) => r.branch_name, text: (r) => r.branch_name },
  { id: "issued_at", label: "Emissão", sort: (r) => r.issued_at, text: (r) => dateText(r.issued_at) },
  { id: "authorized_at", label: "Autorização", sort: (r) => r.authorized_at ?? "", text: (r) => (r.authorized_at ? dateTimeText(r.authorized_at) : "") },
  { id: "created_at", label: "Chegou em", sort: (r) => r.created_at, text: (r) => dateTimeText(r.created_at) },
  { id: "source", label: "Chegou por", sort: (r) => r.source, text: (r) => ARRIVAL_LABELS[r.source] ?? r.source },
  { id: "receipt", label: "Recebida na loja", sort: (r) => r.receipt?.received_at ?? "", text: receiptText },
  { id: "volumes", label: "Volumes da nota", sort: (r) => r.volumes ?? -1, text: (r) => (r.volumes == null ? "" : String(r.volumes)), numeric: true },
  { id: "confirmation", label: "Sefaz", sort: (r) => r.confirmation, text: (r) => CONFIRMATION_LABELS[r.confirmation] ?? r.confirmation },
  { id: "status", label: "Situação", sort: (r) => r.status, text: (r) => STATUS_LABELS[r.status] ?? r.status },
  { id: "checkin", label: "Check-in", sort: (r) => r.checkin_status ?? "", text: (r) => (r.checkin_status ? CHECKIN_LABELS[r.checkin_status] : r.for_entry ? "A fazer" : "") },
  {
    id: "problems",
    label: "Problemas",
    sort: (r) => r.problems.length,
    text: (r) => (r.problems.length === 0 ? okText(r) : r.problems.map((p) => PROBLEM_LABELS[p] ?? p).join(", ")),
    render: (r) => (
      <span className={styles.tags}>
        {r.problems.length === 0 ? (
          <span className={styles.tag} data-tone="ok">
            {okText(r)}
          </span>
        ) : (
          r.problems.map((code) => (
            <span key={code} className={styles.tag} data-tone="warning">
              {PROBLEM_LABELS[code] ?? code}
            </span>
          ))
        )}
      </span>
    ),
  },
  { id: "items", label: "Itens", sort: (r) => r.item_count, text: (r) => String(r.item_count), numeric: true },
  { id: "pending", label: "A ligar", sort: (r) => r.pending_count, text: (r) => String(r.pending_count), numeric: true },
  { id: "products_total", label: "Produtos", ...money((r) => r.products_total) },
  { id: "discount_total", label: "Desconto", ...money((r) => r.discount_total) },
  { id: "freight_total", label: "Frete", ...money((r) => r.freight_total) },
  { id: "insurance_total", label: "Seguro", ...money((r) => r.insurance_total) },
  { id: "other_total", label: "Outras despesas", ...money((r) => r.other_total) },
  { id: "ipi_total", label: "IPI", ...money((r) => r.ipi_total) },
  { id: "st_total", label: "ICMS ST", ...money((r) => r.st_total) },
  { id: "invoice_total", label: "Total da nota", ...money((r) => r.invoice_total) },
  { id: "purpose", label: "Finalidade", sort: (r) => r.purpose, text: (r) => PURPOSES[r.purpose] ?? String(r.purpose) },
  { id: "operation", label: "Tipo", sort: (r) => r.operation_type, text: (r) => (r.operation_type === 1 ? "Saída do emitente" : "Entrada do emitente") },
  { id: "environment", label: "Ambiente", sort: (r) => r.environment, text: (r) => (r.environment === 1 ? "Produção" : "Teste") },
  { id: "protocol", label: "Protocolo", sort: (r) => r.protocol_number, text: (r) => r.protocol_number },
  { id: "access_key", label: "Chave de acesso", sort: (r) => r.access_key, text: (r) => r.access_key },
];


function Card({
  label,
  value,
  foot,
  pressed,
  tone,
  onClick,
}: {
  label: string;
  value: number;
  foot?: string;
  pressed: boolean;
  tone?: "warning";
  onClick: () => void;
}) {
  return (
    <button type="button" className={styles.card} aria-pressed={pressed} data-tone={value > 0 ? tone : undefined} onClick={onClick}>
      <span className={styles.label}>{label}</span>
      <span className={styles.value}>{value.toLocaleString("pt-BR")}</span>
      {foot && <span className={styles.foot}>{foot}</span>}
    </button>
  );
}

/** Confirma a saída da nota da tela, com o motivo. O XML continua guardado e a chave fica livre. */
function DiscardDialog({ row, onClose, onDone }: { row: PanelRow; onClose: () => void; onDone: (notice: string) => void }) {
  const dialog = useRef<HTMLDialogElement>(null);
  const [state, action, pending] = useActionState<ItemFormState, FormData>(discardFromPanel, {});
  const title = discardTitle(row);
  useEffect(() => {
    dialog.current?.showModal();
  }, []);
  useEffect(() => {
    if (state.done) onDone(state.notice ?? "");
  }, [state, onDone]);
  return (
    <dialog
      ref={dialog}
      className={styles.dialog}
      aria-labelledby="tirar-nota-titulo"
      onClose={onClose}
      onClick={(event) => {
        // Clique fora da caixa fecha.
        if (event.target === dialog.current) dialog.current?.close();
      }}
    >
      <form action={action} onSubmit={keepValues(action)} className={styles.dialogBody}>
        <h2 id="tirar-nota-titulo">Tirar da tela</h2>
        <p>
          <strong>{title}</strong>, {moneyText(row.invoice_total)}.
        </p>
        <input type="hidden" name="id" value={row.id} />
        <input type="hidden" name="title" value={title} />
        <label>
          Motivo
          <ReasonInput place="purchase.remove" required autoFocus />
        </label>
        <p className={styles.dialogHint}>
          A nota sai da entrada de mercadoria. O XML continua guardado e ela pode ser importada de novo depois, pelo XML
          avulso.
        </p>
        <ErrorNotice error={state.error} />
        <div className={styles.dialogActions}>
          <button type="button" onClick={() => dialog.current?.close()}>
            Voltar
          </button>
          <button type="submit" className={styles.discardConfirm} disabled={pending}>
            {pending ? "Tirando…" : "Tirar da tela"}
          </button>
        </div>
      </form>
    </dialog>
  );
}

/** Card recolhido: uma etiqueta pequena, que continua filtrando. */
function Chip({ label, value, pressed, tone, onClick }: { label: string; value: number; pressed: boolean; tone?: "warning"; onClick: () => void }) {
  return (
    <button type="button" className={styles.chip} aria-pressed={pressed} data-tone={value > 0 ? tone : undefined} onClick={onClick}>
      {label} <strong>{value.toLocaleString("pt-BR")}</strong>
    </button>
  );
}

export function EntryPanel({ panel, userId, canManage = false }: { panel: Panel; userId: string; canManage?: boolean }) {
  const router = useRouter();
  // Nota que vai sair da tela (janela de confirmação aberta) e o aviso depois que saiu.
  const [discarding, setDiscarding] = useState<PanelRow | null>(null);
  const [discardNote, setDiscardNote] = useState("");
  const [card, setCard] = useState<CardId>("for_entry");
  const [problem, setProblem] = useState<string | null>(null);
  // Cards recolhidos: escolha da pessoa, guardada no navegador.
  const [collapsedValue, storeCollapsed] = useStoredValue(`suri.notas-entrada.cards.${userId}`);
  const collapsed = collapsedValue === "1";

  const inTop = useMemo(() => panel.rows.filter(inCard[card]), [panel.rows, card]);
  const problemCounts = useMemo(() => {
    const counts: Record<string, number> = {};
    for (const row of inTop) for (const code of row.problems) counts[code] = (counts[code] ?? 0) + 1;
    return counts;
  }, [inTop]);
  const rows = useMemo(() => (problem ? inTop.filter((row) => row.problems.includes(problem)) : inTop), [inTop, problem]);

  const trustedCount = useMemo(() => panel.rows.filter(inCard.trusted).length, [panel.rows]);
  const pickCard = (id: CardId) => {
    setCard(id);
    setProblem(null);
  };
  const pickProblem = (code: string) => setProblem(problem === code ? null : code);

  // Conferência em grupo: notas marcadas na lista ou lidas pela chave.
  // Fica oculta até o usuário pedir; com nota no grupo, continua à vista.
  const [groupOpen, setGroupOpen] = useState(false);
  const [groupIds, setGroupIds] = useState<string[]>([]);
  const [groupKey, setGroupKey] = useState("");
  const [groupNote, setGroupNote] = useState<{ kind: "ok" | "warning"; text: string } | null>(null);
  const group = useMemo(
    () => groupIds.map((id) => panel.rows.find((row) => row.id === id)).filter((row): row is PanelRow => row !== undefined),
    [groupIds, panel.rows],
  );
  const groupShown = groupOpen || group.length > 0;
  const addToGroup = (row: PanelRow) => {
    const reason = groupProblem(group, row);
    if (reason) {
      setGroupNote({ kind: "warning", text: reason });
      return;
    }
    setGroupIds([...group.map((item) => item.id), row.id]);
    setGroupNote({ kind: "ok", text: `Nota ${row.number} de ${row.supplier_name} no grupo.` });
  };
  const removeFromGroup = (id: string) => {
    setGroupIds(group.filter((item) => item.id !== id).map((item) => item.id));
    setGroupNote(null);
  };
  const readKey = () => {
    const key = keyOf(groupKey);
    if (!key) return;
    setGroupKey("");
    const row = panel.rows.find((item) => item.access_key === key);
    if (!row) {
      setGroupNote({
        kind: "warning",
        text: key.length === 44 ? "Não há nota com essa chave na entrada de mercadoria." : "A chave de acesso tem 44 caracteres. Leia ou digite de novo.",
      });
      return;
    }
    addToGroup(row);
  };
  const groupColumn = useMemo<DataTableColumn<PanelRow>>(
    () => ({
      id: "group",
      label: "Grupo",
      sort: (row) => (groupIds.includes(row.id) ? 0 : 1),
      text: (row) => (groupIds.includes(row.id) ? "No grupo" : ""),
      render: (row) =>
        row.for_entry && row.checkin_status !== "done" && row.checkin_status !== "accepted" ? (
          <input
            type="checkbox"
            checked={groupIds.includes(row.id)}
            aria-label={`Conferir a nota ${row.number} em grupo`}
            onClick={(event) => event.stopPropagation()}
            onChange={() => (groupIds.includes(row.id) ? removeFromGroup(row.id) : addToGroup(row))}
          />
        ) : null,
    }),
    // eslint-disable-next-line react-hooks/exhaustive-deps -- as funções de grupo são recriadas a cada desenho; os dados delas estão aqui
    [groupIds, panel.rows],
  );
  const columns = useMemo<DataTableColumn<PanelRow>[]>(
    () => [
      // A coluna de marcar as notas só aparece com a conferência em grupo aberta.
      ...(groupShown ? [groupColumn] : []),
      ...(canManage
        ? [
            {
              id: "discard",
              label: "Tirar da tela",
              sort: (row: PanelRow) => (canDiscard(row) ? 0 : 1),
              text: () => "",
              render: (row: PanelRow) =>
                canDiscard(row) ? (
                  <button
                    type="button"
                    className={styles.discardButton}
                    aria-label={`Tirar da tela a ${discardTitle(row).toLowerCase()}`}
                    onClick={(event) => {
                      event.stopPropagation();
                      setDiscardNote("");
                      setDiscarding(row);
                    }}
                  >
                    Tirar da tela
                  </button>
                ) : null,
            },
          ]
        : []),
      ...COLUMNS,
    ],
    // eslint-disable-next-line react-hooks/exhaustive-deps -- as funções mudam junto com o grupo
    [groupColumn, groupShown, panel.rows, canManage],
  );
  const authorizationFoot =
    panel.cards.awaiting_summaries > 0
      ? `Inclui ${panel.cards.awaiting_summaries} ${panel.cards.awaiting_summaries === 1 ? "resumo esperando" : "resumos esperando"} ciência`
      : "Sem a confirmação da Sefaz";
  const awaiting = card === "authorization" && panel.cards.awaiting_summaries > 0;

  return (
    <div className={styles.panel}>
      <div className={styles.summaryBar}>
        <button
          type="button"
          className={styles.collapse}
          aria-expanded={!collapsed}
          onClick={() => storeCollapsed(collapsed ? null : "1")}
        >
          {collapsed ? "Mostrar resumo" : "Recolher resumo"}
        </button>
      </div>

      {collapsed ? (
        <div className={styles.chips}>
          <Chip label="Notas para entrada" value={panel.cards.for_entry} pressed={card === "for_entry"} onClick={() => pickCard("for_entry")} />
          <Chip label="Chegada confirmada" value={panel.cards.confirmed} pressed={card === "confirmed"} onClick={() => pickCard("confirmed")} />
          <Chip label="Entrada confiável" value={trustedCount} pressed={card === "trusted"} onClick={() => pickCard("trusted")} />
          <Chip
            label="Pendência de autorização"
            value={panel.cards.authorization}
            tone="warning"
            pressed={card === "authorization"}
            onClick={() => pickCard("authorization")}
          />
          <span className={styles.chipDivider} aria-hidden="true" />
          {Object.keys(PROBLEM_LABELS).map((code) => (
            <Chip
              key={code}
              label={PROBLEM_LABELS[code]}
              value={problemCounts[code] ?? 0}
              tone="warning"
              pressed={problem === code}
              onClick={() => pickProblem(code)}
            />
          ))}
          {awaiting && (
            <Link className={styles.chip} href="/notas?aba=ciencia">
              Esperando ciência <strong>{panel.cards.awaiting_summaries}</strong>
            </Link>
          )}
        </div>
      ) : (
        <>
          <div className={styles.cards}>
            <Card label="Notas para entrada" value={panel.cards.for_entry} pressed={card === "for_entry"} onClick={() => pickCard("for_entry")} />
            <Card
              label="Chegada confirmada"
              value={panel.cards.confirmed}
              foot="Confirmadas pela Sefaz"
              pressed={card === "confirmed"}
              onClick={() => pickCard("confirmed")}
            />
            <Card
              label="Entrada confiável"
              value={trustedCount}
              foot="Fornecedor e produtos sem alteração nas últimas 10"
              pressed={card === "trusted"}
              onClick={() => pickCard("trusted")}
            />
            <Card
              label="Pendência de autorização"
              value={panel.cards.authorization}
              tone="warning"
              foot={authorizationFoot}
              pressed={card === "authorization"}
              onClick={() => pickCard("authorization")}
            />
          </div>

          <div className={styles.subcards}>
            {Object.keys(PROBLEM_LABELS).map((code) => (
              <Card
                key={code}
                label={PROBLEM_LABELS[code]}
                value={problemCounts[code] ?? 0}
                tone="warning"
                pressed={problem === code}
                onClick={() => pickProblem(code)}
              />
            ))}
            {awaiting && (
              <Link className={styles.card} href="/notas?aba=ciencia">
                <span className={styles.label}>Esperando ciência</span>
                <span className={styles.value}>{panel.cards.awaiting_summaries}</span>
                <span className={styles.foot}>Abrir a lista de resumos</span>
              </Link>
            )}
          </div>
        </>
      )}

      <div>
        <button
          type="button"
          className={styles.groupToggle}
          aria-expanded={groupShown}
          aria-controls="conferencia-em-grupo"
          disabled={group.length > 0}
          title={group.length > 0 ? "Tire as notas do grupo para fechar" : undefined}
          onClick={() => {
            setGroupOpen(!groupShown);
            setGroupNote(null);
          }}
        >
          {groupShown ? "Fechar a conferência em grupo" : "Conferência em grupo"}
        </button>
      </div>
      <div className={styles.groupBar} id="conferencia-em-grupo" hidden={!groupShown}>
        <label>
          Conferência em grupo: marque as notas na lista ou leia a chave de cada uma
          <input
            value={groupKey}
            placeholder="Chave de acesso da nota (código de barras do DANFE)"
            inputMode="numeric"
            onChange={(event) => setGroupKey(event.target.value)}
            onKeyDown={(event) => {
              if (event.key === "Enter") {
                event.preventDefault();
                readKey();
              }
            }}
          />
        </label>
        {groupNote && (
          <p className={styles.groupNote} data-tone={groupNote.kind} role="status" aria-live="polite">
            {groupNote.text}
          </p>
        )}
        {group.length > 0 && (
          <div className={styles.chips}>
            {group.map((row) => (
              <button key={row.id} type="button" className={styles.chip} title="Tirar do grupo" onClick={() => removeFromGroup(row.id)}>
                Nota {row.number} <strong aria-hidden="true">×</strong>
              </button>
            ))}
            <button
              type="button"
              disabled={group.length < 2}
              onClick={() => router.push(`/notas/conferencia?notas=${group.map((row) => row.id).join(",")}`)}
            >
              {group.length < 2 ? "Escolha mais uma nota do fornecedor" : `Conferir as ${group.length} notas juntas`}
            </button>
            <small>
              {group[0].supplier_name} · até {GROUP_MAX} notas
            </small>
          </div>
        )}
      </div>

      {discardNote && (
        <p className={styles.groupNote} role="status" aria-live="polite">
          {discardNote}
        </p>
      )}
      {discarding && (
        <DiscardDialog
          key={discarding.id}
          row={discarding}
          onClose={() => setDiscarding(null)}
          onDone={(notice) => {
            setDiscarding(null);
            setDiscardNote(notice);
          }}
        />
      )}

      <DataTable
        rows={rows}
        columns={columns}
        storageKey={`suri.tabela.notas-entrada.${userId}`}
        rowKey={(row) => row.id}
        defaultSort={{ id: "created_at", desc: true }}
        resetKey={`${card}|${problem ?? ""}`}
        onRowClick={(row) => router.push(`/notas/${row.id}`)}
        summary={problem ? ` com "${PROBLEM_LABELS[problem]}"` : ""}
        itemLabel={["nota", "notas"]}
        emptyText="Nenhuma nota aqui."
        actions={
          <button type="button" aria-pressed={card === "all"} onClick={() => pickCard("all")}>
            Ver todas, inclusive lançadas
          </button>
        }
      />
    </div>
  );
}
