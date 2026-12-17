import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { PostedInvoicesTable, type PostedRow } from "./list";

export const metadata: Metadata = { title: "Manutenção de notas · Suri" };

type SearchParams = Promise<{
  de?: string;
  ate?: string;
  filial?: string;
  fornecedor?: string;
  numero?: string;
  excluida?: string;
  mantidos?: string;
}>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
const day = (offset = 0) => {
  const date = new Date(Date.now() + offset * 86_400_000);
  return date.toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
};

export default function MaintenancePage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando notas...</p>}>
        <MaintenanceContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function MaintenanceContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/manutencao-notas");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando notas...</p>}>
      <MaintenanceData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function MaintenanceData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "purchases.view") && !can(user, "purchases.manage")) {
    return (
      <>
        <h1>Manutenção de notas</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as notas de compra.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  // Sem período escolhido: os últimos 30 dias de emissão.
  const from = typeof params.de === "string" && DAY.test(params.de) ? params.de : day(-30);
  const to = typeof params.ate === "string" && DAY.test(params.ate) ? params.ate : day();
  const branch = typeof params.filial === "string" ? params.filial : "";
  const supplier = typeof params.fornecedor === "string" ? params.fornecedor.trim().slice(0, 100) : "";
  const number = typeof params.numero === "string" && /^\d{1,9}$/.test(params.numero.trim()) ? params.numero.trim() : "";
  // Com o número da nota, o período não limita: a nota é achada em qualquer data.
  const query = new URLSearchParams({
    ...(number ? { number } : { from, to }),
    ...(branch ? { branch } : {}),
    ...(supplier ? { supplier } : {}),
  });
  const [invoices, branches] = await Promise.all([
    apiFetch<PostedRow[]>(`/admin/purchase-maintenance?${query.toString()}`),
    apiFetch<{ id: string; name: string }[]>("/admin/branches"),
  ]);
  if (!invoices.ok) redirectIfNeeded(invoices.error, "/manutencao-notas");

  // Volta da exclusão da entrada: qual nota e quantos títulos com baixa ficaram.
  const deleted = typeof params.excluida === "string" ? params.excluida.slice(0, 60) : "";
  const kept = typeof params.mantidos === "string" && /^\d{1,3}$/.test(params.mantidos) ? Number(params.mantidos) : 0;

  return (
    <>
      <h1>Manutenção de notas</h1>
      {deleted && (
        <p className={styles.success} role="status">
          Entrada da {deleted} excluída: o estoque e o custo foram desfeitos e a nota pode ser importada de novo.
          {kept > 0 &&
            ` ${kept === 1 ? "O título com baixa ficou" : `Os ${kept} títulos com baixa ficaram`} no contas a pagar e ${
              kept === 1 ? "volta" : "voltam"
            } para a nota se ela for importada de novo.`}
        </p>
      )}
      <section className={styles.card}>
        <p className={styles.hint}>
          Notas de compra já lançadas, para consulta. Na nota, a aba Itens permite corrigir o fracionamento: o estoque, o custo e o
          vínculo com o fornecedor são acertados juntos. Quem tem permissão também pode excluir a entrada da nota.
        </p>
        <form action="/manutencao-notas" className={styles.inline}>
          <label>
            Emissão de
            <input type="date" name="de" defaultValue={from} />
          </label>
          <label>
            Até
            <input type="date" name="ate" defaultValue={to} />
          </label>
          <label>
            Filial
            <select name="filial" defaultValue={branch}>
              <option value="">Todas</option>
              {(branches.ok ? branches.data : []).map((item) => (
                <option key={item.id} value={item.id}>
                  {item.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Fornecedor
            <input name="fornecedor" defaultValue={supplier} maxLength={100} size={24} placeholder="Nome ou CNPJ" />
          </label>
          <label>
            Número
            <input name="numero" defaultValue={number} inputMode="numeric" maxLength={9} size={10} />
          </label>
          <button type="submit">Filtrar</button>
        </form>
        {number && <p className={styles.hint}>Buscando pelo número da nota, em qualquer data de emissão.</p>}
        {!invoices.ok && <ErrorNotice error={invoices.error} />}
        {invoices.ok && (
          <PostedInvoicesTable rows={invoices.data} resetKey={query.toString()} userId={user.userId} />
        )}
        {invoices.ok && invoices.data.length >= 500 && (
          <p className={styles.warning}>Aparecem as 500 notas mais recentes: use os filtros para achar as outras.</p>
        )}
      </section>
    </>
  );
}
