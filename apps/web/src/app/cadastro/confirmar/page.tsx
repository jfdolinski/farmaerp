import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { SuriFigure } from "../../brand/suri-mark";
import login from "../../login/login.module.css";
import styles from "../../terminais/page.module.css";
import { ConfirmForm } from "../form";

// O endereço desta tela leva o link pessoal: não deve aparecer em buscadores nem seguir como referência.
export const metadata: Metadata = {
  title: "Finalizar cadastro · Suri",
  robots: { index: false, follow: false },
  referrer: "no-referrer",
};

type SearchParams = Promise<{ t?: string | string[] }>;

export default function ConfirmSignupPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={login.screen}>
      <span className={login.mark}>
        <SuriFigure className={login.figure} />
        suri
      </span>
      <section className={login.card} aria-labelledby="confirmar-titulo">
        <h1 id="confirmar-titulo">Finalizar cadastro</h1>
        <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
          <ConfirmContent searchParams={searchParams} />
        </Suspense>
      </section>
    </main>
  );
}

async function ConfirmContent({ searchParams }: { searchParams: SearchParams }) {
  const { t } = await searchParams;
  const token = typeof t === "string" && /^[0-9a-f]{64}$/.test(t) ? t : null;
  if (!token) {
    return (
      <div className={styles.stack}>
        <p className={styles.warning}>Este endereço não está completo.</p>
        <p>Abra de novo o endereço que veio no e-mail, ou faça o cadastro outra vez para receber um novo.</p>
        <p>
          <Link href="/cadastro">Fazer o cadastro</Link>
        </p>
      </div>
    );
  }
  return <ConfirmForm token={token} />;
}
