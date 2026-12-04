import type { Metadata } from "next";
import { Suspense } from "react";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Vincular o Suri Equipe · Suri", robots: { index: false } };

type SearchParams = Promise<{ codigo?: string | string[] }>;
const CODE = /^[A-HJ-NP-Z2-9]{8}$/;

/**
 * Página que o celular abre ao ler o QR Code de "Minha conta". Sem login: ela só repassa o código
 * ao app (o botão chama o Suri Equipe instalado) e o mostra para digitar. Quem confere o código é
 * a central, quando o app o usa.
 */
export default function LinkPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.centered}>
      <section className={styles.card}>
        <h1>Vincular o Suri Equipe</h1>
        <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
          <LinkContent searchParams={searchParams} />
        </Suspense>
      </section>
    </main>
  );
}

async function LinkContent({ searchParams }: { searchParams: SearchParams }) {
  const { codigo } = await searchParams;
  const code = typeof codigo === "string" ? codigo.toUpperCase().replace(/[\s-]/g, "") : "";
  if (!CODE.test(code)) {
    return (
      <p className={styles.warning} role="status">
        Este endereço não tem um código de vínculo válido. Na retaguarda, abra Minha conta e gere um código novo.
      </p>
    );
  }
  // O Android abre o app instalado por este endereço; sem o app, o toque não faz nada.
  const open = `intent://app/vincular?codigo=${code}#Intent;scheme=suriequipe;package=br.com.farmaerp.staff_app;end`;
  return (
    <>
      <p>Toque no botão para abrir o app já na sua conta.</p>
      <p>
        <a href={open} className={styles.download} style={{ fontSize: "1.25rem" }}>
          Abrir no Suri Equipe
        </a>
      </p>
      <p>
        Se o app não abrir, abra o Suri Equipe, toque em &quot;Entrar com o código da retaguarda&quot; e digite:{" "}
        <strong>
          {code.slice(0, 4)}-{code.slice(4)}
        </strong>
      </p>
      <p className={styles.hint}>
        O código vale 5 minutos e uma vez só. Ainda não tem o app? <a href="/app-equipe">Baixe aqui</a> e leia o código
        de novo.
      </p>
    </>
  );
}
