import styles from "../../terminais/page.module.css";
import { type MedicineData, medicineRows } from "./medicine-logic";

export { isMedicine } from "./medicine-logic";

/** Dados de medicamento do Catálogo, só para consulta. */
export function MedicineCard({ product }: { product: MedicineData }) {
  return (
    <section className={styles.card}>
      <h2>Medicamento</h2>
      <p className={styles.hint}>
        Estes dados vêm do Catálogo e não são editados aqui. O tipo de receita sai da lista de controle, com a mesma regra do caixa.
      </p>
      <div className={styles.tableWrap}>
        <table>
          <tbody>
            {medicineRows(product).map(([label, value]) => (
              <tr key={label}>
                <th scope="row">{label}</th>
                <td>{value}</td>
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </section>
  );
}
