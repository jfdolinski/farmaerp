import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { can, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import styles from "../../terminais/page.module.css";
import { CreditImportForm } from "./ui";

export const metadata: Metadata = { title: "Importar crediário · Suri" };

export default function CreditImportPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
        <CreditImportContent />
      </Suspense>
    </main>
  );
}

async function CreditImportContent() {
  const user = await requireUser("/crediario/importar");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando...</p>}>
      <div className={styles.header}>
        <h1>Importar crediário</h1>
        <Link href="/crediario">Voltar para o crediário</Link>
      </div>
      {can(user, "credit.import") ? (
        <>
          <section className={styles.card}>
            <h2>Arquivo do sistema anterior</h2>
            <p className={styles.hint}>
              Contas a receber em aberto, detalhado: uma linha por produto de
              cada nota, separado por ponto e vírgula, com os títulos
              cnpj_filial, clientes_id, nome, cpf, data_nasc, data_emissao,
              codigo_produto, quantidade_produto, valor_unitario, valor_total,
              numero_nota_fiscal e data_vencimento.
            </p>
            <CreditImportForm />
          </section>
          <section className={styles.card}>
            <h2>Como funciona</h2>
            <ul className={styles.bullets}>
              <li>
                Cada nota vira uma venda do sistema anterior no crediário do
                cliente, com os produtos e uma parcela no vencimento da nota. O{" "}
                <strong>número da nota</strong> é a chave: enviar o mesmo
                arquivo de novo não duplica nada, e só as notas novas entram.
              </li>
              <li>
                O cliente é achado pelo CPF. Sem CPF válido no arquivo, escolha
                na prévia um cliente já cadastrado ou digite o CPF/CNPJ para
                cadastrar. A escolha fica guardada para as próximas importações.
              </li>
              <li>
                Cliente sem crediário ganha a conta com limite zero: ele paga o
                que deve, e o limite você define na ficha.
              </li>
              <li>
                Multa e juros seguem a regra do crediário da filial, desde o
                vencimento original de cada nota.
              </li>
              <li>
                Essas vendas não mexem no estoque, não geram comissão nem nota
                fiscal e não entram no Painel. Elas aparecem no Receber
                crediário do PDV, no extrato e no score do cliente.
              </li>
              <li>
                O produto é achado pelo código do sistema anterior; o que não
                estiver no cadastro entra com o código.
              </li>
            </ul>
          </section>
        </>
      ) : (
        <section className={styles.card}>
          <p>
            Você não tem permissão para importar o crediário. Peça a permissão
            &quot;Importar o crediário de outro sistema&quot; em Perfis.
          </p>
        </section>
      )}
    </Shell>
  );
}
