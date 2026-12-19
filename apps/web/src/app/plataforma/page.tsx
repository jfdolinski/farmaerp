import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, catalogError, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell, unseenSignupCount } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { CreateTenantForm, IssuerDecision, type PendingIssuer, TenantActions } from "./ui";
import styles from "../terminais/page.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import { LoginImageForm } from "./login-image";
import { CatalogSyncPanel, type CatalogSyncStatus } from "./catalog-sync";
import { TechnicalResponsiblePanel, type TechnicalResponsibleData } from "./responsavel-tecnico";
import { SignupList, type SignupRow } from "./cadastros";
import { type ImportRow, RUNNING } from "../importacoes/labels";
import { ImportList } from "../importacoes/list";
import { AutoRefresh, ImportUploader } from "../importacoes/ui";

export const metadata: Metadata = { title: "Plataforma · Suri" };

interface TenantRow {
  group_id: string;
  name: string;
  created_at: string;
  companies: { legal_name: string; trade_name: string; cnpj_root: string }[];
  branch_count: number;
  user_count: number;
  admin_email: string | null;
}

const dateText = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });
const rootText = (root: string) => `${root.slice(0, 2)}.${root.slice(2, 5)}.${root.slice(5, 8)}`;
/** CNPJ com a pontuação; o alfanumérico tem letras nas 12 primeiras posições. */
const formatCnpj = (value: string) => value.replace(/^([0-9A-Z]{2})([0-9A-Z]{3})([0-9A-Z]{3})([0-9A-Z]{4})(\d{2})$/, "$1.$2.$3/$4-$5");

type SearchParams = Promise<{ aba?: string | string[]; cliente?: string | string[] }>;

export default function PlatformPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a plataforma...</p>}>
        <PlatformContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function PlatformContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/plataforma");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a plataforma...</p>}>
      <PlatformData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function PlatformData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Plataforma</h1>
        <section className={styles.card}>
          <p>Esta área é só do administrador da plataforma.</p>
        </section>
      </>
    );
  }
  const params = await searchParams;
  const requested = typeof params.aba === "string" ? params.aba : "";
  // As buscas da aba pedida saem junto com as da tela, e não uma depois da outra. Os cadastros que
  // este administrador ainda não viu: abrir a aba marca como vistos, então nela a contagem não é pedida.
  const [security, result, issuers, newSignups, loginImage, catalogSync, signups, responsible] = await Promise.all([
    apiFetch<{ exampleSecrets: string[] }>("/platform/security-status"),
    apiFetch<TenantRow[]>("/platform/tenants"),
    apiFetch<PendingIssuer[]>("/platform/import-issuers"),
    requested === "cadastros" ? 0 : unseenSignupCount(),
    requested === "entrada" ? apiFetch<{ sha256: string | null }>("/public/login-image/info") : null,
    requested === "catalogo" ? apiFetch<CatalogSyncStatus>("/platform/catalog-sync") : null,
    requested === "cadastros" ? apiFetch<SignupRow[]>("/platform/signups") : null,
    requested === "responsavel" ? apiFetch<TechnicalResponsibleData>("/platform/technical-responsible") : null,
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/plataforma");
  if (!issuers.ok) redirectIfNeeded(issuers.error, "/plataforma");
  const waiting = issuers.ok ? issuers.data.length : 0;
  const tabs: TabItem[] = [
    { id: "clientes", label: "Clientes", count: result.ok ? result.data.length : undefined },
    { id: "cnpjs", label: "CNPJs aguardando", count: waiting, attention: waiting > 0 },
    { id: "cadastros", label: "Cadastros", count: newSignups > 0 ? newSignups : undefined, attention: newSignups > 0 },
    { id: "nova", label: "Nova empresa" },
    { id: "entrada", label: "Tela de entrada" },
    { id: "importacao", label: "Importação de XML" },
    { id: "catalogo", label: "Catálogo" },
    { id: "responsavel", label: "Responsável técnico" },
  ];
  const tab = activeTab(tabs, params.aba);
  // Importação de XML: o cliente escolhido na lista (depende da lista de clientes).
  const clients = result.ok ? result.data : [];
  const chosen =
    tab === "importacao"
      ? clients.find((row) => typeof params.cliente === "string" && row.group_id === params.cliente)
      : undefined;
  const imports = chosen
    ? await apiFetch<ImportRow[]>(`/platform/imports?groupId=${encodeURIComponent(chosen.group_id)}`)
    : null;
  const importRows = imports?.ok ? imports.data : [];

  return (
    <>
      <div className={styles.header}>
        <h1>Plataforma</h1>
        <nav className={styles.inline} aria-label="Outras telas da plataforma">
          <Link href="/plataforma/suporte">Suporte</Link>
          <Link href="/plataforma/versoes">Versões do PDV</Link>
        </nav>
      </div>
      {security.ok && security.data.exampleSecrets.length > 0 && (
        <p className={styles.error} role="alert">
          Segredos de exemplo em uso neste ambiente: {security.data.exampleSecrets.join(", ")}. Esses valores estão publicados no
          repositório, então qualquer pessoa pode forjar o acesso de um terminal ou abrir certificado e CSC guardados. Troque-os nas
          variáveis de ambiente do serviço da API, no EasyPanel. Para a FISCAL_ENCRYPTION_KEY, ponha o valor atual em
          FISCAL_ENCRYPTION_KEY_PREVIOUS antes de trocar: assim nada precisa ser recadastrado.
        </p>
      )}
      <Tabs base="/plataforma" items={tabs} active={tab}>
        {tab === "clientes" && (
          <section className={styles.card}>
            <h2>Clientes</h2>
            <p className={styles.hint}>
              Ver mostra as telas com os dados do cliente; Entrar para alterar também deixa mudar. As duas valem por até
              2 horas. Cada entrada fica registrada e o cliente a vê em Usuários, em Entradas da plataforma.
            </p>
            {!result.ok && <ErrorNotice error={result.error} />}
            {result.ok && result.data.length === 0 && <p className={styles.hint}>Nenhum cliente cadastrado.</p>}
            {result.ok && result.data.length > 0 && (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Cliente</th>
                      <th>Empresas (raiz do CNPJ)</th>
                      <th>Filiais</th>
                      <th>Usuários</th>
                      <th>Administrador</th>
                      <th>Desde</th>
                      <th>Ações</th>
                    </tr>
                  </thead>
                  <tbody>
                    {result.data.map((row) => (
                      <tr key={row.group_id}>
                        <td>{row.name}</td>
                        <td>
                          {row.companies.map((company) => (
                            <div key={company.cnpj_root}>
                              {company.trade_name || company.legal_name}
                              <small className={styles.hint}> · {rootText(company.cnpj_root)}</small>
                            </div>
                          ))}
                        </td>
                        <td>{row.branch_count}</td>
                        <td>{row.user_count}</td>
                        <td>{row.admin_email ?? "—"}</td>
                        <td>{dateText(row.created_at)}</td>
                        <td>
                          <TenantActions groupId={row.group_id} name={row.name} />
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        )}
        {tab === "cnpjs" && (
          <section className={styles.card}>
            <h2>CNPJs aguardando destino</h2>
            <p className={styles.hint}>
              Notas importadas por um cliente com CNPJ que ele ainda não tem como filial. Criar cadastra a empresa e a
              filial (ou só a filial, quando a empresa de mesma raiz já existe) no cliente que importou, e as notas
              entram sozinhas. Recusar deixa as notas como ignoradas.
            </p>
            {!issuers.ok && <ErrorNotice error={issuers.error} />}
            {issuers.ok && issuers.data.length === 0 && <p className={styles.hint}>Nenhum CNPJ aguardando.</p>}
            {issuers.ok &&
              issuers.data.map((issuer) => (
                <article key={issuer.id} className={styles.card}>
                  <h3>
                    {formatCnpj(issuer.cnpj)} · {issuer.name ?? "Sem nome na nota"}
                  </h3>
                  <p className={styles.hint}>
                    Cliente: <strong>{issuer.group_name}</strong> ·{" "}
                    {issuer.kind === "company" ? "empresa nova" : `filial nova da empresa ${issuer.company_name ?? ""}`}
                    {issuer.state && ` · ${issuer.state}`} · {issuer.notes} nota(s)
                    {issuer.first_emitted_at &&
                      issuer.last_emitted_at &&
                      ` de ${dateText(issuer.first_emitted_at)} a ${dateText(issuer.last_emitted_at)}`}
                  </p>
                  <IssuerDecision issuer={issuer} />
                </article>
              ))}
          </section>
        )}
        {tab === "cadastros" && signups && <SignupList result={signups} />}
        {tab === "nova" && (
          <section className={styles.card}>
            <h2>Nova empresa</h2>
            <p className={styles.hint}>
              Cada empresa cadastrada aqui é um cliente separado: usuários, produtos, clientes, estoque, vendas,
              crediário e descontos só dela, sem aparecer para as outras. Você vê o nome, o CNPJ e as quantidades; para ver o resto, use Ver em Clientes.
              Outros CNPJs do mesmo dono são cadastrados depois pelo administrador da empresa, em Empresas.
            </p>
            <CreateTenantForm />
          </section>
        )}
        {tab === "importacao" && (
          <>
            {importRows.some((row) => RUNNING.has(row.status)) && <AutoRefresh />}
            <section className={styles.card}>
              <h2>Importação de XML para um cliente</h2>
              <p className={styles.hint}>
                Escolha o cliente e envie o arquivo compactado com os XML do sistema anterior. As notas entram no cliente escolhido,
                com o mesmo processamento e o mesmo relatório da importação feita por ele: NFC-e e NF-e autorizadas,
                cada uma na data dela; filiais pelo CNPJ do emitente, produtos pelo código do sistema anterior e
                clientes pelo CPF ou CNPJ. Enviar o mesmo arquivo de novo é seguro: notas repetidas são ignoradas. CNPJs
                que o cliente ainda não tem aparecem em CNPJs aguardando.
              </p>
              <form action="/plataforma" className={styles.inline}>
                <input type="hidden" name="aba" value="importacao" />
                <label>
                  Cliente
                  <select name="cliente" defaultValue={chosen?.group_id ?? ""} required>
                    <option value="" disabled>
                      Escolha o cliente
                    </option>
                    {clients.map((row) => (
                      <option key={row.group_id} value={row.group_id}>
                        {row.name}
                      </option>
                    ))}
                  </select>
                </label>
                <button type="submit">Escolher</button>
              </form>
              {clients.length === 0 && (
                <p className={styles.hint}>Nenhum cliente cadastrado. Cadastre em Nova empresa.</p>
              )}
            </section>
            {chosen && (
              <>
                <section className={styles.card}>
                  <h2>Enviar arquivo de {chosen.name}</h2>
                  <ImportUploader
                    key={chosen.group_id}
                    groupId={chosen.group_id}
                    errors={{ connection: catalogError("FA001"), invalidFile: catalogError("FA740") }}
                  />
                </section>
                <section className={styles.card}>
                  <h2>Arquivos enviados para {chosen.name}</h2>
                  {imports && !imports.ok && <ErrorNotice error={imports.error} />}
                  {imports?.ok && importRows.length === 0 && (
                    <p className={styles.hint}>Nenhum arquivo enviado para este cliente.</p>
                  )}
                  {importRows.length > 0 && <ImportList rows={importRows} base="/plataforma/importacao" userId={user.userId} />}
                </section>
              </>
            )}
          </>
        )}
        {tab === "catalogo" && catalogSync && (
          catalogSync.ok ? (
            <CatalogSyncPanel status={catalogSync.data} />
          ) : (
            <section className={styles.card}>
              <ErrorNotice error={catalogSync.error} />
            </section>
          )
        )}
        {tab === "responsavel" && responsible && (
          responsible.ok ? (
            <TechnicalResponsiblePanel data={responsible.data} />
          ) : (
            <section className={styles.card}>
              <ErrorNotice error={responsible.error} />
            </section>
          )
        )}
        {tab === "entrada" && loginImage && (
          <section className={styles.card}>
            <h2>Imagem da tela de entrada</h2>
            {loginImage.ok ? (
              <LoginImageForm current={loginImage.data.sha256} />
            ) : (
              <ErrorNotice error={loginImage.error} />
            )}
          </section>
        )}
      </Tabs>
    </>
  );
}
