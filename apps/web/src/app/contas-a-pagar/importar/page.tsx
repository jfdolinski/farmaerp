import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, requireUser } from "@/lib/api";
import { Shell } from "../../app-header";
import styles from "../../terminais/page.module.css";
import { PayableImportForm } from "./ui";

export const metadata: Metadata = { title: "Importar contas a pagar · Suri" };

export default function PayableImportPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando...</p>}>
        <PayableImportContent />
      </Suspense>
    </main>
  );
}

async function PayableImportContent() {
  const user = await requireUser("/contas-a-pagar/importar");
  const allowed = can(user, "payables.import");
  const branches = allowed ? await apiFetch<{ id: string; name: string }[]>("/admin/branches") : null;
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando...</p>}>
      <div className={styles.header}>
        <h1>Importar contas a pagar</h1>
        <Link href="/contas-a-pagar">Voltar para as contas a pagar</Link>
      </div>
      {allowed ? (
        <>
          <section className={styles.card}>
            <h2>Arquivo do sistema anterior</h2>
            <p className={styles.hint}>
              Boletos em aberto, uma linha por boleto, em CSV separado por ponto e vírgula, com os títulos cnpj_fornecedor, nome_fornecedor,
              numero_documento, vencimento e valor; desconto, acrescimo e taxa_boleto são opcionais. A coluna cnpj_fornecedor aceita CNPJ ou CPF. Datas como 25/01/2027 e valores como
              1.234,56.
            </p>
            <PayableImportForm branches={branches?.ok ? branches.data : []} />
          </section>
          <section className={styles.card}>
            <h2>Como funciona</h2>
            <ul className={styles.bullets}>
              <li>
                O <strong>CPF ou CNPJ do fornecedor</strong> é a chave: o boleto entra no fornecedor que já tem esse documento; se não houver, o fornecedor é
                cadastrado com o documento e o nome do arquivo.
              </li>
              <li>
                CPF ou CNPJ, número do documento e vencimento identificam o boleto: enviar o mesmo arquivo de novo não duplica nada, nem o que você
                já excluiu, mesclou ou dividiu depois de importar.
              </li>
              <li>Só entram boletos em aberto. Deixe de fora do arquivo o que já foi pago no sistema anterior.</li>
              <li>A linha sem CPF ou CNPJ válido, sem número, sem vencimento ou sem valor é recusada, e as outras entram.</li>
              <li>
                O título importado não tem nota de entrada nem despesa: aparece no contas a pagar com a origem &quot;Importado&quot; e recebe baixa,
                ajuste, mescla, divisão e exclusão como os outros.
              </li>
            </ul>
          </section>
        </>
      ) : (
        <section className={styles.card}>
          <p>
            Você não tem permissão para importar contas a pagar. Peça a permissão &quot;Importar contas a pagar de outro sistema&quot; em Perfis.
          </p>
        </section>
      )}
    </Shell>
  );
}
