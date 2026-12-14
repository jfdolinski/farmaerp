import type { Metadata } from "next";
import { getError } from "@farmaerp/error-catalog";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, catalogError, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import { CatalogKeyForm, type CatalogKeyRow } from "./catalog-keys";
import { type CfopEntryMapRow, Operations, type OperationRow } from "./operations";
import { ReturnTaxForm, type ReturnTaxRow } from "./return-tax";
import { FiscalTables, type TablesQuery } from "./tables";
import {
  CertificateForm,
  CopyCertificateForm,
  CscForm,
  DfeAwarenessToggle,
  DfeConfirmationToggle,
  DfeToggle,
  FiscalRow,
  NfceForm,
  NfceRow,
  RegimeForm,
  SeriesForm,
  SeriesRow,
  StateRegistrationForm,
} from "./ui";

export const metadata: Metadata = { title: "Fiscal · Suri" };

type Param = string | string[] | undefined;
type SearchParams = Promise<{ aba?: Param; tipo?: Param; q?: Param; usados?: Param; codigo?: Param }>;

const single = (value: Param) => (typeof value === "string" ? value : "");

const TABS: TabItem[] = [
  { id: "empresa", label: "Regime e inscrição" },
  { id: "certificado", label: "Certificado" },
  { id: "download", label: "Download de notas" },
  { id: "nfce", label: "NFC-e" },
  { id: "tributacao", label: "Tributação" },
  { id: "ncm", label: "NCM e NBS" },
  { id: "series", label: "Séries" },
  { id: "operacoes", label: "Operações" },
  { id: "devolucao", label: "NF-e de devolução e transferência" },
  { id: "catalogo", label: "Catálogo" },
];

export default function FiscalPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando configuração fiscal...</p>}>
        <FiscalContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function FiscalContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/fiscal");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando configuração fiscal...</p>}>
      <FiscalData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function FiscalData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {

  if (!["fiscal.view", "fiscal.manage", "fiscal.certificate"].some((code) => can(user, code))) {
    return (
      <>
        <h1>Fiscal</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver a configuração fiscal.</p>
        </section>
      </>
    );
  }

  const params = await searchParams;
  const tab = activeTab(TABS, params.aba);
  const tables: TablesQuery = {
    kind: single(params.tipo) === "nbs" ? "nbs" : "ncm",
    query: single(params.q).slice(0, 100),
    used: single(params.usados) === "1",
    code: single(params.codigo).replace(/\D/g, ""),
  };
  // A base da tela e os dados da aba aberta saem juntos, e não um depois do outro.
  const [result, series, coverage, dfe, nfce, returnTax, catalogKeys, operations] = await Promise.all([
    apiFetch<FiscalRow[]>("/admin/fiscal"),
    tab === "series" ? apiFetch<SeriesRow[]>("/admin/fiscal/series") : null,
    tab === "tributacao" ? apiFetch<CoverageRow[]>("/admin/fiscal/tax-coverage") : null,
    tab === "download" ? apiFetch<DfeRow[]>("/admin/dfe/status") : null,
    tab === "nfce" ? apiFetch<NfceRow[]>("/admin/fiscal/nfce") : null,
    tab === "devolucao" ? apiFetch<ReturnTaxRow[]>("/admin/fiscal/return-tax") : null,
    tab === "catalogo" ? apiFetch<{ configured: boolean; branches: CatalogKeyRow[] }>("/admin/catalog-keys") : null,
    tab === "operacoes"
      ? apiFetch<{ can_manage: boolean; operations: OperationRow[]; entry_map: CfopEntryMapRow[] }>("/admin/fiscal/operations")
      : null,
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/fiscal");
  const rows = result.ok ? result.data : [];
  // Problemas da tributação do Catálogo, só das filiais que têm algum.
  const problemBranches = coverage?.ok ? coverage.data.filter((item) => Number(item.catalog_problems) > 0) : [];
  const problems = new Map(
    await Promise.all(
      problemBranches.map(async (item) => {
        const list = await apiFetch<CatalogTaxProblem[]>(`/admin/fiscal/branches/${encodeURIComponent(item.branch_id)}/catalog-tax-problems`);
        return [item.branch_id, list.ok ? list.data : []] as const;
      }),
    ),
  );
  const companies = [...new Set(rows.map((row) => row.company_id))];

  return (
    <>
      <h1>Fiscal</h1>
      <Tabs base="/fiscal" items={TABS} active={tab}>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && rows.length === 0 && (
          <section className={styles.card}>
            <p className={styles.hint}>Nenhuma filial disponível para você.</p>
          </section>
        )}
        {returnTax && (
          <>
            <p className={styles.hint}>
              CFOP e situação tributária das NF-e emitidas pela central. A devolução ao fornecedor é um espelho da
              compra (ICMS, ST e IPI vêm da nota original); a transferência entre filiais vai pelo custo médio da
              origem, e o ICMS e o PIS/COFINS seguem os mesmos códigos abaixo. Confira estes padrões com o contador
              antes de usar em produção.
            </p>
            {!returnTax.ok && <ErrorNotice error={returnTax.error} />}
            {returnTax.ok &&
              returnTax.data.map((row) => (
                <section key={row.branch_id} className={styles.card}>
                  <h2>{row.branch_name}</h2>
                  {row.customized && <p className={styles.hint}>Padrões alterados para esta filial.</p>}
                  <ReturnTaxForm row={row} />
                </section>
              ))}
          </>
        )}
        {operations && (
          <>
            <p className={styles.hint}>
              Cada operação tem o nome que vai na nota como natureza da operação, os parâmetros que valem quando ela
              for executada e os CFOP que fazem parte dela. Um CFOP pertence a uma única operação. A entrada de notas
              de compra e as NF-e de devolução e transferência já seguem este cadastro; a importação de notas antigas
              continua com a regra própria. Confira os CFOP com o contador.
            </p>
            {!operations.ok && <ErrorNotice error={operations.error} />}
            {operations.ok && <Operations rows={operations.data.operations} map={operations.data.entry_map} canManage={operations.data.can_manage} />}
          </>
        )}
        {tab === "ncm" && <FiscalTables params={tables} canManage={can(user, "fiscal.manage")} />}
        {catalogKeys && (
          <>
            <p className={styles.hint}>
              Cada filial é uma empresa no Catálogo, com a própria chave: a filial consulta o Catálogo e recebe a
              tributação da UF dela com essa chave, e as consultas contam na cobrança dela. Gere a chave no Catálogo, em
              Empresas, e cole aqui; ela é conferida no Catálogo antes de ser salva.
            </p>
            {!catalogKeys.ok && <ErrorNotice error={catalogKeys.error} />}
            {catalogKeys.ok && !catalogKeys.data.configured && (
              <p className={styles.warning}>
                A ligação com o Catálogo ainda não está ligada no servidor (falta o endereço do Catálogo na API).
              </p>
            )}
            {catalogKeys.ok &&
              catalogKeys.data.branches.map((row) => (
                <section key={row.branch_id} className={styles.card}>
                  <h2>
                    {row.branch_name}
                    <small className={styles.hint}> · {row.company_name}</small>
                  </h2>
                  <CatalogKeyForm row={row} />
                </section>
              ))}
          </>
        )}
        {tab !== "devolucao" && tab !== "catalogo" && tab !== "ncm" && tab !== "operacoes" &&
          companies.map((companyId) => {
            const branches = rows.filter((row) => row.company_id === companyId);
            return (
              <div key={companyId} className={styles.stack}>
                {tab === "empresa" && (
                  <section className={styles.card}>
                    <h2>{branches[0].company_name}</h2>
                    <RegimeForm row={branches[0]} />
                  </section>
                )}
                {branches.map((row) => (
                  <section key={row.branch_id} className={styles.card}>
                    <h2>{row.branch_name}</h2>
                    <p className={styles.hint}>CNPJ {row.branch_cnpj}</p>
                    {tab === "empresa" && <StateRegistrationForm row={row} />}
                    {tab === "certificado" && (
                      <>
                        <CertificateForm row={row} tooLargeError={catalogError("FA912")} />
                        <CopyCertificateForm
                          row={row}
                          targets={branches.filter(
                            (target) =>
                              target.branch_id !== row.branch_id &&
                              target.can_certificate &&
                              target.branch_cnpj.slice(0, 8) === row.certificate_cnpj?.slice(0, 8),
                          )}
                        />
                      </>
                    )}
                    {dfe &&
                      (dfe.ok ? (
                        <DfeStatus
                          row={dfe.data.find((item) => item.branch_id === row.branch_id)}
                          branchId={row.branch_id}
                        />
                      ) : (
                        <ErrorNotice error={dfe.error} />
                      ))}
                    {nfce && (
                      <>
                        <h3>CSC da NFC-e</h3>
                        <CscForm row={row} />
                        <h3>Emitir NFC-e</h3>
                        {nfce.ok ? (
                          (() => {
                            const item = nfce.data.find((entry) => entry.branch_id === row.branch_id);
                            return item ? <NfceForm row={item} /> : null;
                          })()
                        ) : (
                          <ErrorNotice error={nfce.error} />
                        )}
                      </>
                    )}
                    {coverage &&
                      (coverage.ok ? (
                        <TaxCoverage
                          row={row}
                          coverage={coverage.data.find((item) => item.branch_id === row.branch_id)}
                          problems={problems.get(row.branch_id)}
                        />
                      ) : (
                        <ErrorNotice error={coverage.error} />
                      ))}
                    {series &&
                      (series.ok ? (
                        <BranchSeries rows={series.data.filter((item) => item.branch_id === row.branch_id)} />
                      ) : (
                        <ErrorNotice error={series.error} />
                      ))}
                  </section>
                ))}
              </div>
            );
          })}
        {tab !== "devolucao" && tab !== "catalogo" && tab !== "ncm" && tab !== "operacoes" && (
          <p className={styles.hint}>
            O arquivo, a senha e o código CSC ficam criptografados no servidor e não voltam para a tela.
          </p>
        )}
      </Tabs>
    </>
  );
}

interface DfeRow {
  branch_id: string;
  enabled: boolean;
  has_certificate: boolean;
  last_run_at: string | null;
  next_run_at: string | null;
  last_status: string | null;
  last_message: string | null;
  last_error: string | null;
  waiting_awareness: string;
  can_manage: boolean;
  nfse_last_run_at: string | null;
  nfse_next_run_at: string | null;
  nfse_last_status: string | null;
  nfse_last_message: string | null;
  nfse_last_error: string | null;
  auto_awareness: boolean;
  auto_confirmation: boolean;
  sefaz_environment: number | null;
  last_nsu: string | null;
  max_nsu: string | null;
}

/** Situação do ADN em português. */
const NFSE_STATUS: Record<string, string> = {
  DOCUMENTOS_LOCALIZADOS: "Notas recebidas",
  NENHUM_DOCUMENTO_LOCALIZADO: "Nenhuma nota nova",
  REJEICAO: "Consulta recusada",
};

const dateTimeText = (value: string) =>
  new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" });

/**
 * Situação do download da filial, em dois blocos: as notas de produto (NF-e, pela Sefaz) e as de
 * serviço (NFS-e, pelo Ambiente Nacional). O liga/desliga é um só e vale para os dois.
 */
function DfeStatus({ row, branchId }: { row?: DfeRow; branchId: string }) {
  if (!row) return null;
  const waiting = Number(row.waiting_awareness);
  return (
    <>
      <p className={styles.hint}>
        A cada hora, a filial busca as notas emitidas para o CNPJ dela: as de produto na Sefaz e as de serviço no
        Ambiente Nacional. O mesmo botão liga ou desliga as duas buscas.
      </p>
      {!row.has_certificate && (
        <p className={styles.warning}>Sem certificado digital válido: o download não funciona até enviar um.</p>
      )}
      <p>
        <strong>{row.enabled ? "Ligado." : "Desligado."}</strong>
        {row.enabled && !row.last_run_at && !row.nfse_last_run_at && " A primeira busca começa em até um minuto."}
      </p>
      {row.can_manage && <DfeToggle branchId={branchId} enabled={row.enabled} />}

      <fieldset className={styles.fieldset}>
        <legend>NF-e · notas de produto (Sefaz)</legend>
        <p className={styles.hint}>
          As notas chegam primeiro como resumo, em Notas, esperando a ciência; depois da ciência, o XML completo chega
          sozinho. Em produção, uma nota só é lançada depois de confirmada pela Sefaz.
        </p>
        {!row.enabled && <p className={styles.hint}>Busca desligada.</p>}
        {row.enabled && (
          <p>
            {row.last_run_at ? `Última busca em ${dateTimeText(row.last_run_at)}.` : "Ainda não houve busca."}{" "}
            {row.last_run_at && row.next_run_at && `Próxima a partir de ${dateTimeText(row.next_run_at)}.`}
          </p>
        )}
        {row.enabled && row.sefaz_environment && (
          <p className={styles.hint}>
            {row.sefaz_environment === 1
              ? "Busca na Sefaz de produção: notas de verdade."
              : "Busca na Sefaz de homologação: só notas de teste. As notas reais dos fornecedores não aparecem aqui."}
          </p>
        )}
        {row.enabled && row.last_status === "656" && (
          <p className={styles.warning}>
            A Sefaz pediu para esperar uma hora entre as buscas. A próxima sai sozinha no horário acima; desligar e
            ligar não adianta a busca.
          </p>
        )}
        {row.enabled && row.last_run_at && row.last_nsu && (row.last_status === "137" || Number(row.max_nsu ?? 0) > 0) && (
          <p className={styles.hint}>
            {Number(row.max_nsu ?? row.last_nsu) === 0
              ? "A Sefaz não tem nenhum documento dos últimos 90 dias para este CNPJ."
              : `Posição na Sefaz: documento ${Number(row.last_nsu).toLocaleString("pt-BR")} de ${Number(row.max_nsu ?? row.last_nsu).toLocaleString("pt-BR")}.`}
          </p>
        )}
        {row.enabled && row.last_error && (
          <p className={styles.warning}>
            {getError(row.last_error).message}{" "}
            {row.last_message
              ? row.last_status
                ? `Sefaz: ${row.last_message}`
                : row.last_message
              : getError(row.last_error).action}
          </p>
        )}
        {row.enabled && !row.last_error && row.last_message && (
          <p className={styles.hint}>Resposta da Sefaz: {row.last_message}</p>
        )}
        {waiting > 0 && (
          <p>
            <Link href="/notas?aba=ciencia">
              {waiting === 1
                ? "1 nota aguardando ciência"
                : `${waiting.toLocaleString("pt-BR")} notas aguardando ciência`}
            </Link>
          </p>
        )}
        {row.enabled && (
          <p>
            <strong>Ciência automática {row.auto_awareness ? "ligada" : "desligada"}.</strong>{" "}
            {row.auto_awareness
              ? "O sistema dá a ciência de cada nota nova e o XML completo chega sozinho."
              : "Cada nota espera a ciência em Notas antes de o XML completo chegar."}
          </p>
        )}
        {row.enabled && row.can_manage && <DfeAwarenessToggle branchId={branchId} enabled={row.auto_awareness} />}
        <p>
          <strong>Confirmação da operação automática {row.auto_confirmation ? "ligada" : "desligada"}.</strong>{" "}
          {row.auto_confirmation
            ? "Ao concluir a conferência de uma nota, o sistema informa à Sefaz que a mercadoria chegou."
            : "Depois da conferência, cada nota espera o botão na aba Confirmação da nota."}
        </p>
        {row.can_manage && row.has_certificate && (
          <DfeConfirmationToggle branchId={branchId} enabled={row.auto_confirmation} />
        )}
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>NFS-e · notas de serviço (Ambiente Nacional)</legend>
        <p className={styles.hint}>
          As notas de serviço chegam completas, sem ciência, e aparecem em{" "}
          <Link href="/notas-servico">Notas de serviço</Link>.
        </p>
        {!row.enabled && <p className={styles.hint}>Busca desligada.</p>}
        {row.enabled && (
          <p>
            {row.nfse_last_run_at ? `Última busca em ${dateTimeText(row.nfse_last_run_at)}.` : "Ainda não houve busca."}{" "}
            {row.nfse_last_run_at && row.nfse_next_run_at && `Próxima a partir de ${dateTimeText(row.nfse_next_run_at)}.`}
          </p>
        )}
        {row.enabled && row.nfse_last_run_at && row.nfse_last_error && (
          <p className={styles.warning}>
            {getError(row.nfse_last_error).message}{" "}
            {row.nfse_last_message ? `Ambiente Nacional: ${row.nfse_last_message}` : getError(row.nfse_last_error).action}
          </p>
        )}
        {row.enabled && row.nfse_last_run_at && !row.nfse_last_error && (row.nfse_last_status || row.nfse_last_message) && (
          <p className={styles.hint}>
            Resposta do Ambiente Nacional:{" "}
            {[row.nfse_last_status && (NFSE_STATUS[row.nfse_last_status] ?? row.nfse_last_status), row.nfse_last_message]
              .filter(Boolean)
              .join(" · ")}
          </p>
        )}
      </fieldset>
    </>
  );
}

interface CoverageRow {
  branch_id: string;
  products_total: string;
  products_missing: string;
  catalog_waiting: string;
  catalog_problems: string;
  has_catalog_key: boolean;
}

interface CatalogTaxProblem {
  product_id: string;
  product_code: string;
  product_name: string;
  status: "no_rule" | "incomplete" | "no_reform" | "not_found" | "failed";
  message: string | null;
  fetched_at: string | null;
  reason: string | null;
  ncm: string | null;
}

const PROBLEM_LABELS: Record<CatalogTaxProblem["status"], string> = {
  no_rule: "Sem regra do NCM no estado",
  incomplete: "Regra incompleta",
  no_reform: "Sem IBS/CBS na regra",
  not_found: "NCM fora da tabela",
  failed: "Catálogo sem resposta",
};

const REASON_LABELS: Record<string, string> = {
  no_ncm: "Sem NCM no cadastro",
  no_origin: "Sem origem",
};

function TaxCoverage({
  row,
  coverage,
  problems,
}: {
  row: FiscalRow;
  coverage?: CoverageRow;
  problems?: CatalogTaxProblem[];
}) {
  const total = Number(coverage?.products_total ?? 0);
  const missing = Number(coverage?.products_missing ?? 0);
  const waiting = Number(coverage?.catalog_waiting ?? 0);
  return (
    <>
      {row.tax_regime === null && (
        <p className={styles.warning}>Informe o regime da empresa: sem ele, nenhum produto tem tributação.</p>
      )}
      {!row.state && (
        <p className={styles.warning}>
          Informe o estado da filial em <Link href="/empresas">Empresas e filiais</Link>: sem ele, nenhum produto tem
          tributação.
        </p>
      )}
      {total === 0 && <p className={styles.hint}>Nenhum produto ativo nesta filial.</p>}
      {total > 0 && missing === 0 && (
        <p className={styles.hint}>
          {total === 1
            ? "O único produto ativo tem tributação."
            : `Todos os ${total.toLocaleString("pt-BR")} produtos ativos têm tributação.`}
        </p>
      )}
      {missing > 0 && (
        <p className={styles.warning}>
          Produtos ativos sem tributação: {missing.toLocaleString("pt-BR")} de {total.toLocaleString("pt-BR")}. Eles
          precisam de NCM e origem no cadastro e de uma regra do NCM no estado desta filial (ou da tributação das notas de
          compra).
        </p>
      )}
      {waiting > 0 && (
        <p className={styles.warning}>
          A tabela de NCM ainda não foi baixada do Catálogo: {waiting.toLocaleString("pt-BR")} produto(s) esperando. Veja a
          situação em <Link href="/fiscal?aba=ncm">NCM e NBS</Link>
          {coverage && !coverage.has_catalog_key && (
            <>
              {" "}
              e cadastre a chave da filial na aba <Link href="/fiscal?aba=catalogo">Catálogo</Link>
            </>
          )}
          .
        </p>
      )}
      {problems && problems.length > 0 && (
        <details>
          <summary className={styles.warning}>
            Tributação do Catálogo com problema: {Number(coverage?.catalog_problems ?? problems.length).toLocaleString("pt-BR")}{" "}
            produto(s)
          </summary>
          <p className={styles.hint}>
            A regra do NCM é ajustada no Catálogo; o NCM e a origem, no cadastro do produto (aba Tributação). Enquanto
            isso, vale a tributação que veio das notas de compra, quando houver.
          </p>
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Produto</th>
                  <th>NCM</th>
                  <th>Situação</th>
                  <th>Motivo</th>
                </tr>
              </thead>
              <tbody>
                {problems.map((problem) => (
                  <tr key={problem.product_id}>
                    <td>
                      <Link href={`/produtos/${problem.product_id}?aba=tributacao`}>
                        {problem.product_code} · {problem.product_name}
                      </Link>
                    </td>
                    <td>
                      {problem.ncm ? (
                        <Link href={`/fiscal?aba=ncm&tipo=ncm&codigo=${problem.ncm}`}>{problem.ncm}</Link>
                      ) : (
                        "—"
                      )}
                    </td>
                    <td>{(problem.reason && REASON_LABELS[problem.reason]) ?? PROBLEM_LABELS[problem.status]}</td>
                    <td>{problem.message}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </details>
      )}
    </>
  );
}

function BranchSeries({ rows }: { rows: SeriesRow[] }) {
  if (rows.length === 0) {
    return (
      <p className={styles.hint}>
        Nenhum terminal emissor nesta filial. As séries são criadas quando um terminal de caixa ou autoatendimento é
        aprovado.
      </p>
    );
  }
  return (
    <>
      {rows.map((row) => (
        <SeriesForm key={row.id} row={row} />
      ))}
      <p className={styles.hint}>
        Se a filial veio de outro sistema, informe o próximo número da série antiga. Depois da primeira nota, a série
        não muda mais.
      </p>
    </>
  );
}
