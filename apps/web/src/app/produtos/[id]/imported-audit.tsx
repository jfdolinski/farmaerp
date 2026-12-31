import Link from "next/link";
import { costText, dateTimeText, quantityText } from "../../notas/format";
import styles from "../../terminais/page.module.css";

export interface ImportedFractionEvent {
  id: string;
  at: string;
  author: string | null;
  branch_name: string;
  note_id: string;
  series: number;
  number: number;
  supplier_code: string | null;
  fraction_before: number;
  fraction: number;
  quantity_before: number;
  quantity_after: number;
  cost_before: number | null;
  cost_after: number | null;
  /** Falso: o saldo já tinha sido contado depois da nota, e só o custo mudou. */
  stock_changed: boolean;
  reason: string;
}

/** Auditoria do reprocessamento das notas importadas do produto, da mais recente para a mais antiga. */
export function ImportedFractionAudit({ events }: { events: ImportedFractionEvent[] }) {
  if (events.length === 0) return <p className={styles.hint}>Nenhuma nota importada deste produto foi reprocessada.</p>;
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Quando</th>
            <th>Por</th>
            <th>Nota</th>
            <th>Filial</th>
            <th>Fracionamento</th>
            <th>Quantidade</th>
            <th>Custo por unidade</th>
            <th>Estoque</th>
            <th>Motivo</th>
          </tr>
        </thead>
        <tbody>
          {events.map((event) => (
            <tr key={event.id}>
              <td style={{ whiteSpace: "nowrap" }}>{dateTimeText(event.at)}</td>
              <td>{event.author ?? "—"}</td>
              <td>
                <Link href={`/notas-importadas/${event.note_id}`}>
                  NF-e {event.series}/{event.number}
                </Link>
                {event.supplier_code && <small className={styles.hint}> Código {event.supplier_code}</small>}
              </td>
              <td>{event.branch_name}</td>
              <td>
                {quantityText(event.fraction_before)} → {quantityText(event.fraction)}
              </td>
              <td>
                {quantityText(event.quantity_before)} → {quantityText(event.quantity_after)}
              </td>
              <td>{event.cost_before === null ? "—" : `${costText(event.cost_before)} → ${costText(event.cost_after)}`}</td>
              <td>{event.stock_changed ? "Acertado" : "Não mudou (já contado)"}</td>
              <td>{event.reason}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
