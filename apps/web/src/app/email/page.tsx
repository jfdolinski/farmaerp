import type { Metadata } from "next";
import { getError } from "@farmaerp/error-catalog";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { AccountForm, MailAccount, PasswordForm, TestButton } from "./ui";

export const metadata: Metadata = { title: "E-mail das filiais · Suri" };

type SearchParams = Promise<{
  aba?: string | string[];
  filial?: string | string[];
}>;

interface MailMessageRow {
  id: string;
  received_at: string | null;
  read_at: string;
  outcome: "imported" | "duplicate" | "ignored" | "problem";
  xml_count: number;
  imported_count: number;
  invoice_ids: string[];
  reason_code: string | null;
}

interface BranchMail {
  branch_id: string;
  branch_name: string;
  account: MailAccount | null;
  /** Download da Sefaz ligado: a nota que chega pelo e-mail é confirmada por ele. */
  dfe_enabled: boolean;
  messages: MailMessageRow[];
  history: {
    kind: string;
    detail: Record<string, unknown>;
    occurred_at: string;
    user_name: string | null;
  }[];
}

const TABS: TabItem[] = [
  { id: "conta", label: "Conta" },
  { id: "notas", label: "Notas recebidas" },
  { id: "historico", label: "Histórico" },
];

const OUTCOME_TEXT: Record<MailMessageRow["outcome"], string> = {
  imported: "Nota importada",
  duplicate: "Já estava no sistema",
  ignored: "Ignorada",
  problem: "Anexo com problema",
};
const OUTCOME_CLASS: Record<MailMessageRow["outcome"], "active" | "pending" | "revoked"> = {
  imported: "active",
  duplicate: "active",
  ignored: "pending",
  problem: "revoked",
};

const FIELD_LABELS: Record<string, string> = {
  address: "endereço",
  smtp_host: "servidor de envio",
  smtp_port: "porta de envio",
  imap_host: "servidor de leitura",
  imap_port: "porta de leitura",
  send_corrections: "enviar cartas de correção",
  fetch_invoices: "baixar XML das notas",
  send_purchases: "enviar compras aos clientes",
};

const valueText = (value: unknown) =>
  value === true ? "ligado" : value === false ? "desligado" : String(value);

/** O que aconteceu, em palavras (a senha nunca aparece, só que foi trocada). */
function eventText(event: BranchMail["history"][number]): string {
  if (event.kind === "created")
    return `Conta criada com ${valueText(event.detail.address)}`;
  if (event.kind === "password_set") return "Senha de app informada";
  if (event.kind === "tested") {
    const code =
      typeof event.detail.code === "string" ? event.detail.code : null;
    return event.detail.ok
      ? "Teste de conexão funcionou"
      : `Teste de conexão falhou: ${code ? getError(code).message : "erro"}`;
  }
  return Object.entries(event.detail)
    .map(([field, change]) => {
      const { from, to } = change as { from: unknown; to: unknown };
      return `${FIELD_LABELS[field] ?? field}: ${valueText(from)} → ${valueText(to)}`;
    })
    .join("; ");
}

export default function MailPage({
  searchParams,
}: {
  searchParams: SearchParams;
}) {
  return (
    <main className={styles.page}>
      <Suspense
        fallback={
          <p className={styles.hint}>Carregando o e-mail das filiais...</p>
        }
      >
        <MailContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function MailContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/email");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o e-mail das filiais...</p>}>
      <MailData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function MailData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "mail.manage")) {
    return (
      <>
        <h1>E-mail das filiais</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para configurar o e-mail das filiais.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<BranchMail[]>("/admin/mail/accounts");
  if (!result.ok) redirectIfNeeded(result.error, "/email");
  const rows = result.ok ? result.data : [];
  const params = await searchParams;
  const wanted = typeof params.filial === "string" ? params.filial : undefined;
  const current = rows.find((row) => row.branch_id === wanted) ?? rows[0];
  const tab = activeTab(TABS, params.aba);
  const account = current?.account ?? null;

  return (
    <>
      <h1>E-mail das filiais</h1>
      <p className={styles.hint}>
        Cada filial tem a própria conta. Ela envia os pedidos de carta de
        correção e as compras aos clientes, e lê a caixa para baixar o XML das
        notas de entrada.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {rows.length > 1 && (
        <nav className={styles.inline} aria-label="Filial">
          {rows.map((row) => (
            <Link
              key={row.branch_id}
              href={`/email?filial=${row.branch_id}${tab === "conta" ? "" : `&aba=${tab}`}`}
              aria-current={
                row.branch_id === current?.branch_id ? "page" : undefined
              }
              className={
                row.branch_id === current?.branch_id ? styles.active : undefined
              }
            >
              {row.branch_name}
              {row.account?.last_test_ok ? " ✓" : ""}
            </Link>
          ))}
        </nav>
      )}
      {current && (
        <>
          <h2>{current.branch_name}</h2>
          <Tabs
            base="/email"
            items={TABS}
            active={tab}
            keep={{ filial: current.branch_id }}
          >
            {tab === "conta" && (
              <>
                <section className={styles.card}>
                  <h3>Situação</h3>
                  {!account && (
                    <p>
                      Esta filial ainda não tem e-mail. Preencha a conta abaixo.
                    </p>
                  )}
                  {account && (
                    <ul className={styles.bullets}>
                      <li>Conta: {account.address}</li>
                      <li>
                        Senha de app:{" "}
                        {account.password_set_at
                          ? `informada em ${dateTimeText(account.password_set_at)}`
                          : "não informada"}
                      </li>
                      {account.auth_failed_at && (
                        <li className={styles.warning}>
                          O servidor recusou a senha em {dateTimeText(account.auth_failed_at)}. A leitura da caixa e o
                          envio ficam parados até a senha ser trocada (ou por 6 horas).
                        </li>
                      )}
                      <li>
                        Último teste:{" "}
                        {account.last_test_at
                          ? `${account.last_test_ok ? "funcionou" : `falhou (${getError(account.last_test_code ?? "FA626").message})`} em ${dateTimeText(account.last_test_at)}`
                          : "ainda não testada"}
                      </li>
                    </ul>
                  )}
                  {account?.password_set_at && (
                    <TestButton branchId={current.branch_id} />
                  )}
                </section>
                <section className={styles.card}>
                  <h3>Conta</h3>
                  <AccountForm
                    key={current.branch_id}
                    branchId={current.branch_id}
                    account={account}
                  />
                </section>
                {account && (
                  <section className={styles.card}>
                    <h3>Senha de app</h3>
                    <PasswordForm
                      key={current.branch_id}
                      branchId={current.branch_id}
                      setAt={account.password_set_at}
                    />
                  </section>
                )}
              </>
            )}
            {tab === "notas" && (
              <section className={styles.card}>
                <h3>Leitura da caixa de entrada</h3>
                {!account?.fetch_invoices ? (
                  <p className={styles.hint}>
                    A leitura está desligada. Ligue “baixar XML das notas” na aba Conta para o sistema importar os XML
                    que os fornecedores mandam para este e-mail.
                  </p>
                ) : (
                  <ul className={styles.bullets}>
                    <li>
                      A cada 15 minutos o sistema lê as mensagens novas, importa os XML de NF-e destinados a esta filial
                      (soltos ou em arquivo compactado) e marca como lida a mensagem de onde saiu a nota. Na primeira
                      leitura, olha só os últimos 30 dias.
                    </li>
                    <li>
                      Última leitura:{" "}
                      {account.inbox_last_run_at
                        ? `${dateTimeText(account.inbox_last_run_at)}${account.inbox_last_code ? ` (falhou: ${getError(account.inbox_last_code).message})` : ""}`
                        : "ainda não leu"}
                    </li>
                    {!current.dfe_enabled && (
                      <li className={styles.warning}>
                        O download da Sefaz está desligado nesta filial: a nota que chega pelo e-mail não é confirmada
                        pela Sefaz e, em produção, não pode ser lançada. Ligue o download em Fiscal.
                      </li>
                    )}
                  </ul>
                )}
                {current.messages.length === 0 && <p className={styles.hint}>Nenhuma mensagem com XML lida ainda.</p>}
                {current.messages.length > 0 && (
                  <div className={styles.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>Recebida</th>
                          <th>Resultado</th>
                          <th>XML</th>
                          <th>Notas</th>
                        </tr>
                      </thead>
                      <tbody>
                        {current.messages.map((message) => (
                          <tr key={message.id}>
                            <td>
                              {message.received_at ? dateTimeText(message.received_at) : "—"}
                              <small className={styles.hint}> lida em {dateTimeText(message.read_at)}</small>
                            </td>
                            <td>
                              <span className={`${styles.badge} ${styles[OUTCOME_CLASS[message.outcome]]}`}>
                                {OUTCOME_TEXT[message.outcome]}
                              </span>
                              {message.reason_code && (
                                <small className={styles.hint}> {getError(message.reason_code).message}</small>
                              )}
                            </td>
                            <td>{message.xml_count}</td>
                            <td>
                              {message.invoice_ids.length === 0
                                ? "—"
                                : message.invoice_ids.map((id, index) => (
                                    <span key={id}>
                                      {index > 0 && ", "}
                                      <Link href={`/notas/${id}`}>Nota {index + 1}</Link>
                                    </span>
                                  ))}
                            </td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
                <p className={styles.hint}>Mostra as 30 mensagens mais recentes. Mensagem sem XML não aparece aqui.</p>
              </section>
            )}
            {tab === "historico" && (
              <section className={styles.card}>
                {current.history.length === 0 && (
                  <p className={styles.hint}>Nada registrado ainda.</p>
                )}
                {current.history.length > 0 && (
                  <div className={styles.tableWrap}>
                    <table>
                      <thead>
                        <tr>
                          <th>Quando</th>
                          <th>O quê</th>
                          <th>Quem</th>
                        </tr>
                      </thead>
                      <tbody>
                        {current.history.map((event, index) => (
                          <tr key={`${event.occurred_at}-${index}`}>
                            <td>{dateTimeText(event.occurred_at)}</td>
                            <td>{eventText(event)}</td>
                            <td>{event.user_name ?? "Sistema"}</td>
                          </tr>
                        ))}
                      </tbody>
                    </table>
                  </div>
                )}
                <p className={styles.hint}>
                  Mostra as 20 mudanças mais recentes.
                </p>
              </section>
            )}
          </Tabs>
        </>
      )}
    </>
  );
}
