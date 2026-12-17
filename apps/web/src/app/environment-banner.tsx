import { connection } from "next/server";
import { buildStamp } from "./build-stamp";
import styles from "./environment-banner.module.css";

/**
 * Evita confundir a homologação com a loja real nas telas sem menu (entrada e afins): uma etiqueta
 * discreta sob a marca, junto da versão. Nas telas com menu ela fica no pé do menu, ao lado da versão
 * (shell/sidebar.tsx), e esta some. Lê o ambiente ao atender a requisição.
 */
export async function EnvironmentBanner() {
  await connection();
  if (process.env.APP_ENV !== "homologation") {
    return null;
  }
  const version = buildStamp(process.env.NEXT_PUBLIC_BUILD_TIME);
  return (
    <div className={styles.banner} role="status" data-env-banner="" title="Ambiente de testes, sem dados reais">
      Homologação <span className={styles.detail}>· ambiente de testes</span>
      {version && <span className={styles.version}> · versão {version}</span>}
    </div>
  );
}
