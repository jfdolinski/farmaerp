import styles from "../terminais/page.module.css";
import { type EntryTrust, trustPending, trustSummary } from "./trust";

/** O sinal da entrada confiável no Resumo da nota, ou o que falta para ela receber o sinal. */
export function TrustNotice({ trust }: { trust: EntryTrust }) {
  if (trust.trusted) {
    return (
      <p className={styles.success} role="status">
        <strong>✓ Entrada confiável.</strong> O fornecedor e todos os produtos desta nota têm as últimas {trust.required}{" "}
        entradas sem alteração no fracionamento.
      </p>
    );
  }
  return (
    <details className={styles.hint}>
      <summary>Ainda não é entrada confiável. {trustSummary(trust)}</summary>
      <ul className={styles.bullets}>
        {trustPending(trust).map((line) => (
          <li key={line}>{line}</li>
        ))}
      </ul>
    </details>
  );
}
