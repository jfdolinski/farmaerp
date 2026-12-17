import styles from "../terminais/page.module.css";

export interface LabelPrint {
  id: string;
  created_at: string;
  branch_name: string;
  template_name: string;
  user_name: string;
  label_count: number;
  product_count: number;
}

/** Últimas emissões de etiquetas das filiais que a pessoa vê. */
export function History({ prints }: { prints: LabelPrint[] }) {
  if (prints.length === 0) return <p className={styles.hint}>Nenhuma emissão de etiquetas ainda.</p>;
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Quando</th>
            <th>Filial</th>
            <th>Modelo</th>
            <th>Quem emitiu</th>
            <th>Produtos</th>
            <th>Etiquetas</th>
          </tr>
        </thead>
        <tbody>
          {prints.map((print) => (
            <tr key={print.id}>
              <td>{new Date(print.created_at).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" })}</td>
              <td>{print.branch_name}</td>
              <td>{print.template_name}</td>
              <td>{print.user_name}</td>
              <td>{print.product_count}</td>
              <td>{print.label_count}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}
