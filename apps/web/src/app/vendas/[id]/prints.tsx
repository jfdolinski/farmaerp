import styles from "../../terminais/page.module.css";
import { dateTimeText, PRINT_LABELS, PRINT_PIECES, PRINT_REASONS } from "../labels";

/** Um passo da impressão, como o banco manda (app.sale_prints), do mais novo para o mais antigo. */
export interface SalePrint {
  id: string;
  at: string;
  piece: string;
  reprint: boolean;
  outcome: string;
  problem: boolean;
  reason: string | null;
  printer: string;
  terminal: string;
  by: string | null;
}

/** Histórico da impressão dos comprovantes da venda. */
export function SalePrintsSection({ prints }: { prints: SalePrint[] }) {
  if (prints.length === 0) return null;
  return (
    <section className={styles.card}>
      <h2>Impressão</h2>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Quando</th>
              <th>Documento</th>
              <th>Situação</th>
              <th>Impressora</th>
              <th>Terminal</th>
              <th>Operador</th>
            </tr>
          </thead>
          <tbody>
            {prints.map((row) => (
              <tr key={row.id}>
                <td>{dateTimeText(row.at)}</td>
                <td>
                  {PRINT_PIECES[row.piece] ?? row.piece}
                  {row.reprint && " (reimpressão)"}
                </td>
                <td>
                  <span className={row.problem ? styles.warning : undefined}>
                    {PRINT_LABELS[row.outcome] ?? row.outcome}
                    {row.reason && `: ${PRINT_REASONS[row.reason] ?? row.reason}`}
                  </span>
                </td>
                <td>{row.printer}</td>
                <td>{row.terminal}</td>
                <td>{row.by ?? ""}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
      <p className={styles.hint}>
        &quot;Saiu da fila&quot; quer dizer que o Windows entregou o cupom à impressora. Algumas impressoras não avisam quando falta papel.
      </p>
    </section>
  );
}
