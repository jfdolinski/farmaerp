import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { can, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import styles from "../../terminais/page.module.css";
import { ImportForm } from "./ui";

/** Arquivo, não tela: link comum, sem o roteador. */
const MODEL_URL = "/produtos/importar/modelo";

export const metadata: Metadata = { title: "Importar produtos · Suri" };

export default function ImportProductsPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
        <ImportProductsContent />
      </Suspense>
    </main>
  );
}

async function ImportProductsContent() {
  const user = await requireUser("/produtos/importar");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando...</p>}>
      <div className={styles.header}>
        <h1>Importar produtos</h1>
        <Link href="/produtos">Voltar para produtos</Link>
      </div>
      {can(user, "products.manage") ? (
        <>
          <section className={styles.card}>
            <h2>Planilha</h2>
            <p className={styles.hint}>
              Salve a planilha como CSV, com estas colunas: código anterior, código de barras, descrição, departamento,
              fabricante, preço de custo, margem (markup %) e preço de venda.{" "}
              <a href={MODEL_URL} download>
                Baixar o modelo
              </a>.
            </p>
            <ImportForm />
          </section>
          <section className={styles.card}>
            <h2>Como funciona</h2>
            <ul className={styles.bullets}>
              <li>
                O <strong>código anterior</strong> identifica o produto: se já existe, a linha atualiza o cadastro; se
                não existe, cria. Enviar a mesma planilha de novo não duplica nada.
              </li>
              <li>Na atualização, coluna em branco não mexe no que já está cadastrado.</li>
              <li>Produto sem código de barras entra com o código anterior como código interno.</li>
              <li>O departamento que ainda não existe é criado na estrutura de produtos.</li>
              <li>
                Sem preço de venda, ele é calculado: custo mais a margem (markup). Preço e custo valem para todas
                as filiais e exigem a permissão de alterar preços.
              </li>
              <li>Primeiro confira: a conferência mostra o que vai acontecer e as linhas com erro, sem gravar.</li>
            </ul>
          </section>
        </>
      ) : (
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar produtos.</p>
        </section>
      )}
    </Shell>
  );
}
