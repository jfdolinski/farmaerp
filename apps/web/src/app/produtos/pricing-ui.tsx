import styles from "../terminais/page.module.css";

export interface Pricing {
  can_edit: boolean;
  network: { margin_percent: number | null; reference_cost: number | null } | null;
  branches: { branch_id: string; branch_name: string; margin_percent: number | null; reference_cost: number | null; own: boolean; can_edit: boolean }[];
  history: { created_at: string; branch_name: string | null; margin_percent: number | null; reference_cost: number | null; reason: string | null; user_name: string | null }[];
}

const percentText = (value: number | null) => (value === null ? "—" : `${value.toLocaleString("pt-BR", { maximumFractionDigits: 2 })}%`);
const costText = (value: number | null) =>
  value === null ? "—" : value.toLocaleString("pt-BR", { style: "currency", currency: "BRL", maximumFractionDigits: 4 });
const whenText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

/** Histórico de margem e custo de referência, da rede e das lojas. */
export function PricingHistory({ history }: { history: Pricing["history"] }) {
  if (history.length === 0) return null;
  return (
    <details className={styles.reason}>
      <summary>Histórico de margem e custo</summary>
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              <th>Quando</th>
              <th>Onde</th>
              <th>Margem</th>
              <th>Custo</th>
              <th>Motivo</th>
              <th>Quem</th>
            </tr>
          </thead>
          <tbody>
            {history.map((row, index) => (
              <tr key={index}>
                <td>{whenText(row.created_at)}</td>
                <td>{row.branch_name ?? "Rede"}</td>
                <td>{percentText(row.margin_percent)}</td>
                <td>{costText(row.reference_cost)}</td>
                <td>{row.reason ?? ""}</td>
                <td>{row.user_name ?? ""}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </details>
  );
}
