import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { kindLabel, kindNfce, PAYMENT_KINDS, percentText, receiptPrintLabel } from "./kinds";
import { type BranchOption, PaymentFormEditor, type PaymentFormRow } from "./ui";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Formas de pagamento · Suri" };

type SearchParams = Promise<{ inativas?: string; historico?: string }>;

interface HistoryRow {
  kind: "created" | "changed" | "activated" | "deactivated";
  data: { name: string; kind: string; card_brand: string | null; fee_percent: number; settlement_days: number; position: number; pix?: { branch_name: string | null; pix_name: string }[]; auto_print_check_coupon?: boolean; receipt_print?: string };
  user_name: string | null;
  at: string;
}

const EVENT_LABELS: Record<HistoryRow["kind"], string> = {
  created: "Cadastrada",
  changed: "Alterada",
  activated: "Ativada",
  deactivated: "Desativada",
};

const dateTime = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" });

export default function PaymentFormsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando formas de pagamento...</p>}>
        <PaymentFormsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function PaymentFormsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/formas-pagamento");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando formas de pagamento...</p>}>
      <PaymentFormsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function PaymentFormsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const params = await searchParams;
  const inactive = params.inativas === "1";
  const canManage = can(user, "payment_forms.manage");

  if (!canManage && !can(user, "sales.view")) {
    return (
      <>
        <h1>Formas de pagamento</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver as formas de pagamento.</p>
        </section>
      </>
    );
  }

  const historyId = canManage && params.historico && /^[0-9a-f-]{36}$/.test(params.historico) ? params.historico : null;
  // O histórico só precisa do id que veio no endereço: sai junto com a lista.
  const [result, history, branchList] = await Promise.all([
    apiFetch<PaymentFormRow[]>(`/admin/payment-forms${inactive ? "?inativas=1" : ""}`),
    historyId ? apiFetch<HistoryRow[]>(`/admin/payment-forms/${historyId}/history`) : null,
    // Filiais para a conta do Pix por QR Code (só quem cadastra).
    canManage ? apiFetch<BranchOption[]>("/admin/branches") : null,
  ]);
  const branches = branchList?.ok ? branchList.data.map(({ id, name }) => ({ id, name })) : [];
  if (!result.ok) redirectIfNeeded(result.error, "/formas-pagamento");
  const rows = result.ok ? result.data : [];
  const historyRow = historyId ? rows.find((row) => row.id === historyId) : undefined;
  const keep = inactive ? "inativas=1&" : "";

  return (
    <>
      <h1>Formas de pagamento</h1>
      <p className={styles.hint}>
        As formas que o caixa mostra no pagamento, na ordem definida. Cada forma tem um tipo, que decide o troco (só no
        dinheiro), o código na NFC-e e o desconto por forma de pagamento. A taxa e os dias para receber ficam guardados
        para o financeiro. Depois de usada numa venda, o tipo não muda; para tirar do caixa, desative.
      </p>
      {canManage && (
        <NewEntry label="Nova forma de pagamento">
          <section className={styles.card}>
            <h2>Nova forma de pagamento</h2>
            <PaymentFormEditor branches={branches} />
          </section>
        </NewEntry>
      )}
      {historyId && (
        <section className={styles.card}>
          <h2>Histórico{historyRow ? ` de ${historyRow.name}` : ""}</h2>
          {history && !history.ok && <ErrorNotice error={history.error} />}
          {history?.ok && history.data.length === 0 && <p className={styles.hint}>Sem registros.</p>}
          {history?.ok && history.data.length > 0 && (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Quando</th>
                    <th>O que</th>
                    <th>Quem</th>
                    <th>Como ficou</th>
                  </tr>
                </thead>
                <tbody>
                  {history.data.map((event, index) => (
                    <tr key={`${event.at}-${index}`}>
                      <td>{dateTime(event.at)}</td>
                      <td>{EVENT_LABELS[event.kind]}</td>
                      <td>{event.user_name ?? "—"}</td>
                      <td>
                        {event.data.name} · {kindLabel(event.data.kind)}
                        {event.data.card_brand ? ` · ${event.data.card_brand}` : ""} · taxa {percentText(event.data.fee_percent)}% ·{" "}
                        {event.data.settlement_days} dias · ordem {event.data.position}
                        {event.data.pix?.length
                          ? ` · QR Code Pix: ${event.data.pix.map((p) => `${p.branch_name ?? "todas as filiais"} (${p.pix_name})`).join(", ")}`
                          : ""}
                        {event.data.auto_print_check_coupon ? " · imprime o cupom de conferência" : ""}
                        {event.data.receipt_print && event.data.receipt_print !== "automatic"
                          ? ` · cupom: ${receiptPrintLabel(event.data.receipt_print).toLowerCase()}`
                          : ""}
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          <p>
            <Link href={`/formas-pagamento${inactive ? "?inativas=1" : ""}`}>Fechar o histórico</Link>
          </p>
        </section>
      )}
      <section className={styles.card}>
        <form className={styles.inline} method="get">
          <label className={styles.check}>
            <input type="checkbox" name="inativas" value="1" defaultChecked={inactive} />
            Mostrar inativas
          </label>
          <button type="submit">Atualizar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && rows.length === 0 && <p className={styles.hint}>Nenhuma forma de pagamento.</p>}
        {rows.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Ordem</th>
                  <th>Nome no caixa</th>
                  <th>Tipo</th>
                  <th>NFC-e</th>
                  <th>Bandeira</th>
                  <th>Autorização</th>
                  <th>Impressão do cupom</th>
                  <th>Cupom de conferência</th>
                  <th>Taxa</th>
                  <th>Dias para receber</th>
                  <th>Situação</th>
                  {canManage && <th />}
                </tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <tr key={row.id}>
                    <td>{row.position}</td>
                    <td>
                      {row.name}
                      {row.used && <small>Já usada em vendas</small>}
                    </td>
                    <td>
                      {kindLabel(row.kind)}
                      {row.pix.length > 0 && <small>QR Code Pix</small>}
                    </td>
                    <td>{kindNfce(row.kind)}</td>
                    <td>{row.card_brand ?? "—"}</td>
                    <td>{row.asks_authorization ? "Pede" : "—"}</td>
                    <td>{receiptPrintLabel(row.receipt_print)}</td>
                    <td>{row.auto_print_check_coupon ? "Imprime" : "—"}</td>
                    <td>{percentText(row.fee_percent)}%</td>
                    <td>{row.settlement_days}</td>
                    <td>{row.active ? "Ativa" : "Inativa"}</td>
                    {canManage && (
                      <td>
                        <details>
                          <summary>Editar</summary>
                          <PaymentFormEditor row={row} branches={branches} />
                        </details>
                        <Link href={`/formas-pagamento?${keep}historico=${row.id}`}>Histórico</Link>
                      </td>
                    )}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        <p className={styles.hint}>
          Tipos: {PAYMENT_KINDS.map((kind) => `${kind.label} (NFC-e ${kind.nfce})`).join(", ")}.
        </p>
      </section>
    </>
  );
}
