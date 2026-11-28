"use client";

import Link from "next/link";
import { useRouter } from "next/navigation";
import { useMemo, useState } from "react";
import { cnpjText } from "../fornecedores/format";
import styles from "./entrada.module.css";
import { ARRIVAL_LABELS, CONFIRMATION_LABELS, dateText, dateTimeText, moneyText, STATUS_LABELS } from "./format";

export interface PanelRow {
  id: string;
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
  cancelled_at: string | null;
  created_at: string;
  item_count: number;
  pending_count: number;
  for_entry: boolean;
  checkin_status: "divergent" | "done" | "accepted" | null;
  problems: string[];
}

export interface Panel {
  cards: { for_entry: number; confirmed: number; authorization: number; awaiting_summaries: number };
  problems: Record<string, number>;
  rows: PanelRow[];
}

type CardId = "for_entry" | "confirmed" | "authorization" | "all";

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
  authorization: (row) => row.for_entry && row.confirmation !== "confirmed",
  all: () => true,
};

interface Column {
  id: string;
  label: string;
  /** Valor para ordenar (número ou texto). */
  sort: (row: PanelRow) => number | string;
  /** Texto mostrado e usado no filtro. */
  text: (row: PanelRow) => string;
  numeric?: boolean;
}

const money = (pick: (row: PanelRow) => number) => ({
  sort: (row: PanelRow) => Number(pick(row)),
  text: (row: PanelRow) => moneyText(pick(row)),
  numeric: true,
});

/** Todo o cabeçalho da nota. */
const COLUMNS: Column[] = [
  { id: "number", label: "Nota", sort: (r) => Number(r.number), text: (r) => String(r.number), numeric: true },
  { id: "series", label: "Série", sort: (r) => r.series, text: (r) => String(r.series), numeric: true },
  { id: "supplier", label: "Fornecedor", sort: (r) => r.supplier_name, text: (r) => r.supplier_name },
  { id: "emitter_cnpj", label: "CNPJ do emitente", sort: (r) => r.emitter_cnpj, text: (r) => cnpjText(r.emitter_cnpj) },
  { id: "emitter_name", label: "Razão social do emitente", sort: (r) => r.emitter_name, text: (r) => r.emitter_name },
  { id: "branch", label: "Filial", sort: (r) => r.branch_name, text: (r) => r.branch_name },
  { id: "issued_at", label: "Emissão", sort: (r) => r.issued_at, text: (r) => dateText(r.issued_at) },
  { id: "authorized_at", label: "Autorização", sort: (r) => r.authorized_at ?? "", text: (r) => (r.authorized_at ? dateTimeText(r.authorized_at) : "") },
  { id: "created_at", label: "Chegou em", sort: (r) => r.created_at, text: (r) => dateTimeText(r.created_at) },
  { id: "source", label: "Chegou por", sort: (r) => r.source, text: (r) => ARRIVAL_LABELS[r.source] ?? r.source },
  { id: "confirmation", label: "Sefaz", sort: (r) => r.confirmation, text: (r) => CONFIRMATION_LABELS[r.confirmation] ?? r.confirmation },
  { id: "status", label: "Situação", sort: (r) => r.status, text: (r) => STATUS_LABELS[r.status] ?? r.status },
  { id: "checkin", label: "Check-in", sort: (r) => r.checkin_status ?? "", text: (r) => (r.checkin_status ? CHECKIN_LABELS[r.checkin_status] : r.for_entry ? "A fazer" : "") },
  { id: "problems", label: "Problemas", sort: (r) => r.problems.length, text: (r) => r.problems.map((p) => PROBLEM_LABELS[p] ?? p).join(", ") },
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

/** Sem acento e em minúsculas, para o filtro achar "Sao" em "São". */
const fold = (value: string) => value.normalize("NFD").replace(/[̀-ͯ]/g, "").toLowerCase();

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

export function EntryPanel({ panel }: { panel: Panel }) {
  const router = useRouter();
  const [card, setCard] = useState<CardId>("for_entry");
  const [problem, setProblem] = useState<string | null>(null);
  const [sort, setSort] = useState<{ id: string; desc: boolean }>({ id: "created_at", desc: true });
  const [filters, setFilters] = useState<Record<string, string>>({});

  const inTop = useMemo(() => panel.rows.filter(inCard[card]), [panel.rows, card]);
  const problemCounts = useMemo(() => {
    const counts: Record<string, number> = {};
    for (const row of inTop) for (const code of row.problems) counts[code] = (counts[code] ?? 0) + 1;
    return counts;
  }, [inTop]);
  const shown = useMemo(() => {
    const active = Object.entries(filters).filter(([, value]) => value.trim() !== "");
    const column = COLUMNS.find((c) => c.id === sort.id) ?? COLUMNS[0];
    return inTop
      .filter((row) => (problem ? row.problems.includes(problem) : true))
      .filter((row) =>
        active.every(([id, value]) => {
          const col = COLUMNS.find((c) => c.id === id);
          return col ? fold(col.text(row)).includes(fold(value.trim())) : true;
        }),
      )
      .sort((x, y) => {
        const a = column.sort(x);
        const b = column.sort(y);
        const order = typeof a === "number" && typeof b === "number" ? a - b : String(a).localeCompare(String(b), "pt-BR");
        return sort.desc ? -order : order;
      });
  }, [inTop, problem, filters, sort]);

  const pickCard = (id: CardId) => {
    setCard(id);
    setProblem(null);
  };
  const toggleSort = (id: string) => setSort((current) => ({ id, desc: current.id === id ? !current.desc : false }));

  return (
    <div className={styles.panel}>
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
          label="Pendência de autorização"
          value={panel.cards.authorization}
          tone="warning"
          foot={
            panel.cards.awaiting_summaries > 0
              ? `Inclui ${panel.cards.awaiting_summaries} ${panel.cards.awaiting_summaries === 1 ? "resumo esperando" : "resumos esperando"} ciência`
              : "Sem a confirmação da Sefaz"
          }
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
            onClick={() => setProblem(problem === code ? null : code)}
          />
        ))}
        {card === "authorization" && panel.cards.awaiting_summaries > 0 && (
          <Link className={styles.card} href="/notas?aba=ciencia">
            <span className={styles.label}>Esperando ciência</span>
            <span className={styles.value}>{panel.cards.awaiting_summaries}</span>
            <span className={styles.foot}>Abrir a lista de resumos</span>
          </Link>
        )}
      </div>

      <div className={styles.toolbar}>
        <p>
          {shown.length.toLocaleString("pt-BR")} {shown.length === 1 ? "nota" : "notas"}
          {problem ? ` com "${PROBLEM_LABELS[problem]}"` : ""}. Clique no título para ordenar; digite no campo abaixo dele para filtrar.
        </p>
        <div>
          <button type="button" aria-pressed={card === "all"} onClick={() => pickCard("all")}>
            Ver todas, inclusive lançadas
          </button>{" "}
          {Object.values(filters).some((v) => v.trim()) && (
            <button type="button" onClick={() => setFilters({})}>
              Limpar filtros
            </button>
          )}
        </div>
      </div>

      <div className={styles.tableWrap}>
        <table className={styles.table}>
          <thead>
            <tr>
              {COLUMNS.map((column) => (
                <th key={column.id}>
                  <button type="button" className={styles.sort} aria-pressed={sort.id === column.id} onClick={() => toggleSort(column.id)}>
                    {column.label}
                    {sort.id === column.id ? (sort.desc ? " ▼" : " ▲") : ""}
                  </button>
                </th>
              ))}
            </tr>
            <tr>
              {COLUMNS.map((column) => (
                <th key={column.id}>
                  <input
                    className={styles.filter}
                    aria-label={`Filtrar ${column.label.toLowerCase()}`}
                    value={filters[column.id] ?? ""}
                    onChange={(event) => setFilters({ ...filters, [column.id]: event.target.value })}
                  />
                </th>
              ))}
            </tr>
          </thead>
          <tbody>
            {shown.length === 0 && (
              <tr>
                <td colSpan={COLUMNS.length}>Nenhuma nota aqui.</td>
              </tr>
            )}
            {shown.map((row) => (
              <tr key={row.id} className={styles.row} onClick={() => router.push(`/notas/${row.id}`)}>
                {COLUMNS.map((column) => (
                  <td key={column.id} data-num={column.numeric ? "" : undefined}>
                    {column.id === "number" ? (
                      <Link href={`/notas/${row.id}`} onClick={(event) => event.stopPropagation()}>
                        {column.text(row)}
                      </Link>
                    ) : column.id === "problems" ? (
                      <span className={styles.tags}>
                        {row.problems.length === 0 ? (
                          <span className={styles.tag} data-tone="ok">
                            {!row.for_entry ? "Sem problema" : row.checkin_status === "done" ? "Pronta para lançar" : "Pronta para o check-in"}
                          </span>
                        ) : (
                          row.problems.map((code) => (
                            <span key={code} className={styles.tag} data-tone="warning">
                              {PROBLEM_LABELS[code] ?? code}
                            </span>
                          ))
                        )}
                      </span>
                    ) : (
                      column.text(row)
                    )}
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
