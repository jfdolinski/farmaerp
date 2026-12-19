import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { AutoRefresh } from "../importacoes/ui";
import facts from "../plataforma/catalog-sync.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import styles from "../terminais/page.module.css";
import { dateTimeText } from "../vendas/labels";
import { CONNECTION_STATUS, MESSAGE_STATUS, NOTICES, phoneText, type BlockedNumber, type WhatsappBranch, type WhatsappMessage, type WhatsappNotice } from "./labels";
import { BlockedTable, BlockForm, MessageTable } from "./list";
import { ConnectPanel, DisconnectButton, LimitsForm, NoticeForm, ResumeButton, TestForm } from "./ui";

export const metadata: Metadata = { title: "WhatsApp · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

interface Overview {
  configured: boolean;
  branches: WhatsappBranch[];
  blocked: BlockedNumber[];
}

const TABS: TabItem[] = [
  { id: "numero", label: "Número" },
  { id: "automaticas", label: "Mensagens automáticas" },
  { id: "mensagens", label: "Mensagens" },
  { id: "bloqueados", label: "Não enviar para" },
];

const DAY = /^\d{4}-\d{2}-\d{2}$/;
const one = (value: string | string[] | undefined) => (typeof value === "string" ? value : "");
const dayOf = (date: Date) => date.toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" });
const LOADING = "Carregando o WhatsApp...";

export default function WhatsappPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>{LOADING}</p>}>
        <WhatsappContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function WhatsappContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/whatsapp");
  return (
    <Shell user={user} loading={<p className={styles.hint}>{LOADING}</p>}>
      <WhatsappData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function WhatsappData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "whatsapp.manage")) {
    return (
      <>
        <h1>WhatsApp</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para administrar o WhatsApp das filiais.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const tab = activeTab(TABS, params.aba);
  const today = dayOf(new Date());
  const from = DAY.test(one(params.de)) ? one(params.de) : today;
  const to = DAY.test(one(params.ate)) && one(params.ate) >= from ? one(params.ate) : from > today ? from : today;
  const status = one(params.situacao) in MESSAGE_STATUS ? one(params.situacao) : "";

  const result = await apiFetch<Overview>("/admin/whatsapp");
  if (!result.ok) redirectIfNeeded(result.error, "/whatsapp");
  const rows = result.ok ? result.data.branches : [];
  const current = rows.find((row) => row.branch_id === one(params.filial)) ?? rows[0];

  let messages: WhatsappMessage[] = [];
  let messagesError = null;
  if (tab === "mensagens" && current) {
    const query = new URLSearchParams({ from, to, branchId: current.branch_id });
    if (status) query.set("status", status);
    const list = await apiFetch<WhatsappMessage[]>(`/admin/whatsapp/messages?${query}`);
    if (list.ok) messages = list.data;
    else messagesError = list.error;
  }

  let notices: WhatsappNotice[] = [];
  let noticesError = null;
  if (tab === "automaticas" && current) {
    const list = await apiFetch<WhatsappNotice[]>(`/admin/whatsapp/${current.branch_id}/notices`);
    if (list.ok) notices = list.data;
    else noticesError = list.error;
  }

  const shared = Boolean(current?.uses_branch_id);
  // Quem pode emprestar o número: filiais com número próprio.
  const others = rows
    .filter((row) => row.branch_id !== current?.branch_id && row.configured && !row.uses_branch_id)
    .map((row) => ({ id: row.branch_id, name: row.branch_name }));
  const moving = messages.some((message) => message.status === "pending") || current?.status === "connecting";

  return (
    <>
      {moving && <AutoRefresh />}
      <h1>WhatsApp</h1>
      <p className={styles.hint}>
        Cada filial conecta o próprio número e envia mensagens em ritmo controlado. O sistema só envia: as respostas
        chegam no celular da filial.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {result.ok && !result.data.configured && (
        <section className={styles.card}>
          <p className={styles.warning}>
            O serviço do WhatsApp ainda não está ligado neste servidor. As mensagens ficam na fila e nenhum número pode
            ser conectado até a instalação ser concluída (veja o passo a passo em docs/deploy.md).
          </p>
        </section>
      )}
      {rows.length > 1 && (
        <nav className={styles.inline} aria-label="Filial">
          {rows.map((row) => (
            <Link
              key={row.branch_id}
              href={`/whatsapp?filial=${row.branch_id}${tab === "numero" ? "" : `&aba=${tab}`}`}
              aria-current={row.branch_id === current?.branch_id ? "page" : undefined}
              className={row.branch_id === current?.branch_id ? styles.active : undefined}
            >
              {row.branch_name}
              {row.status === "connected" ? " ✓" : ""}
            </Link>
          ))}
        </nav>
      )}
      {current && (
        <>
          <h2>{current.branch_name}</h2>
          <Tabs base="/whatsapp" items={TABS} active={tab} keep={{ filial: current.branch_id }}>
            {tab === "numero" && (
              <>
                <section className={styles.card}>
                  <h3>Situação</h3>
                  <dl className={facts.facts}>
                    <div>
                      <dt>Número</dt>
                      <dd>
                        {shared ? `O de ${current.uses_branch_name}` : ""}
                        {shared && current.phone ? ": " : ""}
                        {current.phone ? phoneText(current.phone) : shared ? "" : "Nenhum conectado"}
                      </dd>
                    </div>
                    <div>
                      <dt>Conexão</dt>
                      <dd className={current.status === "connected" ? undefined : styles.warning}>
                        {CONNECTION_STATUS[current.status]}
                        {current.status_at ? ` desde ${dateTimeText(current.status_at)}` : ""}
                      </dd>
                    </div>
                    <div>
                      <dt>Enviadas na última hora</dt>
                      <dd>
                        {current.sent_hour} de {current.hourly_limit}
                      </dd>
                    </div>
                    <div>
                      <dt>Enviadas hoje</dt>
                      <dd>
                        {current.sent_today} de {current.daily_limit}
                      </dd>
                    </div>
                    <div>
                      <dt>Na fila desta filial</dt>
                      <dd>{current.pending}</dd>
                    </div>
                    <div>
                      <dt>Horário de envio</dt>
                      <dd>
                        {current.window_start} às {current.window_end}
                      </dd>
                    </div>
                  </dl>
                  {current.paused_until && (
                    <>
                      <p className={styles.warning}>
                        O envio foi pausado depois de várias falhas seguidas e volta sozinho em{" "}
                        {dateTimeText(current.paused_until)}. Confira se o número continua conectado no celular antes de
                        retomar.
                      </p>
                      {!shared && <ResumeButton branchId={current.branch_id} />}
                    </>
                  )}
                  {shared && (
                    <p className={styles.hint}>
                      Esta filial usa o número de outra. Para conectar, desconectar ou retomar o envio, abra a filial{" "}
                      {current.uses_branch_name}.
                    </p>
                  )}
                  {!shared && result.ok && result.data.configured && (
                    <>
                      {current.status !== "connected" && (
                        <ConnectPanel key={current.branch_id} branchId={current.branch_id} status={current.status} />
                      )}
                      {current.status !== "disconnected" && <DisconnectButton branchId={current.branch_id} />}
                    </>
                  )}
                </section>
                <section className={styles.card}>
                  <h3>Ritmo de envio</h3>
                  <p className={styles.hint}>
                    Enviar devagar protege o número. As mensagens saem uma por vez, com o intervalo abaixo, só dentro do
                    horário e até os limites; o que passar fica na fila para depois.
                  </p>
                  <LimitsForm key={current.branch_id} branch={current} others={others} />
                </section>
                <section className={styles.card}>
                  <h3>Enviar um teste</h3>
                  <TestForm key={current.branch_id} branchId={current.branch_id} />
                </section>
              </>
            )}
            {tab === "automaticas" && (
              <>
                <section className={styles.card}>
                  <p className={styles.hint}>
                    Só recebe o cliente que autorizou as mensagens pelo WhatsApp (no cadastro dele, em Consentimentos) e
                    tem telefone no cadastro. A mesma nota ou o mesmo vencimento nunca gera duas mensagens, e tudo sai no
                    ritmo do número. Os avisos do crediário entram na fila uma vez ao dia, de madrugada, e saem a partir
                    do horário de envio.
                  </p>
                  {!current.configured && (
                    <p className={styles.warning}>
                      Esta filial ainda não tem WhatsApp. Conecte um número na aba Número (ou escolha o de outra filial)
                      para as mensagens saírem.
                    </p>
                  )}
                  {noticesError && <ErrorNotice error={noticesError} />}
                </section>
                {notices.map((notice) => (
                  <section className={styles.card} key={notice.kind}>
                    <h3>
                      {NOTICES[notice.kind].title}
                      {notice.enabled ? " (ligada)" : " (desligada)"}
                    </h3>
                    <NoticeForm key={`${current.branch_id}.${notice.kind}`} branchId={current.branch_id} notice={notice} />
                  </section>
                ))}
              </>
            )}
            {tab === "mensagens" && (
              <section className={styles.card}>
                <form method="get" action="/whatsapp" className={styles.inline}>
                  <input type="hidden" name="filial" value={current.branch_id} />
                  <input type="hidden" name="aba" value="mensagens" />
                  <label>
                    De
                    <input type="date" name="de" defaultValue={from} max={today} />
                  </label>
                  <label>
                    Até
                    <input type="date" name="ate" defaultValue={to} max={today} />
                  </label>
                  <label>
                    Situação
                    <select name="situacao" defaultValue={status}>
                      <option value="">Todas</option>
                      {Object.entries(MESSAGE_STATUS).map(([value, label]) => (
                        <option key={value} value={value}>
                          {label}
                        </option>
                      ))}
                    </select>
                  </label>
                  <button type="submit">Filtrar</button>
                </form>
                {messagesError && <ErrorNotice error={messagesError} />}
                <MessageTable rows={messages} userId={user.userId} resetKey={`${current.branch_id}.${from}.${to}.${status}`} />
                <p className={styles.hint}>
                  O telefone aparece com o meio escondido. “Entregue” e “Lida” dependem do aviso do WhatsApp; quem
                  desliga a confirmação de leitura fica em “Entregue”. Mostra até 2.000 mensagens do período.
                </p>
              </section>
            )}
            {tab === "bloqueados" && (
              <section className={styles.card}>
                <p className={styles.hint}>
                  Números que pediram para não receber mensagens. Vale para todas as filiais: nada entra na fila para
                  eles, e o que já estava na fila é cancelado.
                </p>
                <BlockForm />
                <BlockedTable rows={result.ok ? result.data.blocked : []} userId={user.userId} />
              </section>
            )}
          </Tabs>
        </>
      )}
    </>
  );
}
