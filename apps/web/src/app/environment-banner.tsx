import { connection } from "next/server";
import styles from "./environment-banner.module.css";

/**
 * Evita confundir a homologação com a loja real: uma etiqueta discreta logo abaixo do logotipo, em
 * todas as telas. Lê o ambiente ao atender a requisição.
 */
export async function EnvironmentBanner() {
  await connection();
  if (process.env.APP_ENV !== "homologation") {
    return null;
  }
  return (
    <div className={styles.banner} role="status" data-env-banner="" title="Ambiente de testes, sem dados reais">
      Homologação <span className={styles.detail}>· ambiente de testes</span>
    </div>
  );
}
