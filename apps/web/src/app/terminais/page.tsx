import type { Metadata } from "next";
import QRCode from "qrcode";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type ApiResult, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import { siteOrigin } from "../minha-conta/origin";
import {
  AddTerminal,
  Installer,
  OfflineMinutesForm,
  SaleSettingsForm,
  SellerOption,
  ReturnDaysForm,
  MinMarginForm,
  ProfitBandsForm,
  AutoRefresh } from "./ui";
import styles from "./page.module.css";
import { activeTab, TabItem, Tabs } from "../shell/tabs";
import { TerminalTable, type MonitorRow } from "./list";
import { CounterLinkForm, CounterTable, type CounterRow } from "./counters";
import { PrintServerTable, type PrintServerRow } from "./print-servers";

export const metadata: Metadata = { title: "Terminais · Suri" };

interface TerminalSeries {
  terminal_id: string;
  model: "55" | "65";
  series: number;
}



type SearchParams = Promise<{ aba?: string | string[] }>;

export default function TerminalsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando terminais...</p>}>
        <TerminalsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function TerminalsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/terminais");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando terminais...</p>}>
      <TerminalsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

/** Versão liberada de um app de Android, com o endereço e o QR Code para abrir no aparelho. */
async function apkQr(release: ApiResult<Installer> | null, origin: string | null, path: string) {
  if (!release?.ok || !origin) return null;
  const url = `${origin}${path}`;
  return { ...release.data, url, qr: await QRCode.toDataURL(url, { margin: 1, width: 180, errorCorrectionLevel: "M" }) };
}

async function TerminalsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const canView = can(user, "terminals.view");
  const canRequest = can(user, "terminals.request");
  const canApprove = can(user, "terminals.approve");
  const canBlock = can(user, "terminals.block");
  const canRevoke = can(user, "terminals.revoke");
  const canStructure = can(user, "structure.manage");
  const [series, terminals, branches, sellers, installer, printServer, android, doorCounter, origin, printServers, counters] = await Promise.all([
    apiFetch<TerminalSeries[]>("/admin/fiscal/series"),
    apiFetch<MonitorRow[]>("/admin/terminals"),
    apiFetch<
      {
        id: string;
        name: string;
        offline_zero_stock_minutes: number;
        quote_validity_days: number;
        seller_pin_required: boolean;
        return_days: number;
        min_margin_percent: number | null;
        min_margin_release: boolean;
        profit_blue_percent: number | null;
        profit_green_percent: number | null;
        profit_yellow_percent: number | null;
      }[]
    >("/admin/branches"),
    canApprove ? apiFetch<SellerOption[]>("/admin/terminals/seller-options") : null,
    canRequest ? apiFetch<{ installer: Installer | null }>("/admin/pdv-installer") : null,
    // Suri Impressão: sem versão liberada, a API responde FA337 e o link não aparece.
    canRequest ? apiFetch<Installer>("/suri-impressao/versao") : null,
    // PDV para Android: sem versão liberada, a API responde FA398 e o QR Code não aparece.
    canRequest ? apiFetch<Installer>("/pdv-android/versao") : null,
    // Suri Contador: sem versão liberada, a API responde FA471 e o QR Code não aparece.
    canRequest ? apiFetch<Installer>("/suri-contador/versao") : null,
    siteOrigin(),
    canView ? apiFetch<PrintServerRow[]>("/admin/print-servers") : null,
    canView ? apiFetch<CounterRow[]>("/admin/counters") : null,
  ]);
  const [androidApp, doorCounterApp] = await Promise.all([apkQr(android, origin, "/pdv-android"), apkQr(doorCounter, origin, "/suri-contador")]);
  const seriesOf = (id: string) =>
    (series.ok ? series.data : [])
      .filter((item) => item.terminal_id === id)
      .map((item) => `${item.model === "65" ? "NFC-e" : "NF-e"} série ${item.series}`)
      .join(" · ");

  if (!terminals.ok) redirectIfNeeded(terminals.error, "/terminais");

  const pendingCount = terminals.ok ? terminals.data.filter((row) => row.status === "pending").length : 0;
  const hasBranches = branches.ok && branches.data.length > 0;
  const tabs: TabItem[] = [
    ...(canView
      ? [
          {
            id: "situacao",
            label: "Situação",
            count: terminals.ok ? terminals.data.length : undefined,
            attention: pendingCount > 0 && canApprove,
          },
        ]
      : []),
    ...(canRequest ? [{ id: "novo", label: "Cadastrar terminal" }] : []),
    ...(canStructure && hasBranches ? [{ id: "filiais", label: "Regras por filial" }] : []),
  ];

  if (tabs.length === 0) {
    return (
      <>
        <h1>Terminais</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os terminais.</p>
        </section>
      </>
    );
  }
  const tab = activeTab(tabs, (await searchParams).aba);

  return (
    <>
      <h1>Terminais</h1>
      {/* Só a aba Situação muda sozinha (terminal ligando, sincronizando); as outras são formulários. */}
      {tab === "situacao" && <AutoRefresh />}

      <Tabs base="/terminais" items={tabs} active={tab}>
        {tab === "novo" && (
          <AddTerminal
            branches={branches.ok ? branches.data : []}
            installer={installer?.ok ? installer.data.installer : null}
            printServer={printServer?.ok ? printServer.data : null}
            android={androidApp}
            doorCounter={doorCounterApp}
          />
        )}

        {tab === "filiais" && branches.ok && (
          <section className={styles.card}>
            <h2>Tempo para o PDV contar como sem internet</h2>
            <p className={styles.hint}>
              A venda com estoque negativo é sempre liberável por quem tem &quot;Vender com estoque negativo&quot;.
              Depois deste tempo sem sincronizar, a liberação fica registrada também como feita sem internet. Cada
              terminal pode ter uma exceção, na tabela abaixo.
            </p>
            <ul className={styles.bullets}>
              {branches.data.map((branch) => (
                <li key={branch.id}>
                  <strong>{branch.name}</strong>{" "}
                  <OfflineMinutesForm scope="branch" id={branch.id} current={branch.offline_zero_stock_minutes} />
                </li>
              ))}
            </ul>
          </section>
        )}

        {tab === "filiais" && branches.ok && (
          <section className={styles.card}>
            <h2>Orçamento, vendedor, devolução, margem mínima e cor da lucratividade</h2>
            <p className={styles.hint}>
              Por quanto tempo o orçamento vale no caixa, se o vendedor digita o PIN junto com o código, o prazo de
              devolução, a margem mínima da venda e as faixas da cor da lucratividade do item.
            </p>
            <ul className={styles.bullets}>
              {branches.data.map((branch) => (
                <li key={branch.id}>
                  <strong>{branch.name}</strong>{" "}
                  <SaleSettingsForm id={branch.id} days={branch.quote_validity_days} pin={branch.seller_pin_required} />{" "}
                  <ReturnDaysForm id={branch.id} days={branch.return_days} />{" "}
                  <MinMarginForm id={branch.id} percent={branch.min_margin_percent} release={branch.min_margin_release} />
                  <ProfitBandsForm
                    id={branch.id}
                    blue={branch.profit_blue_percent}
                    green={branch.profit_green_percent}
                    yellow={branch.profit_yellow_percent}
                  />
                </li>
              ))}
            </ul>
          </section>
        )}

        {tab === "situacao" && (
          <section className={styles.card}>
            <h2>Situação dos terminais</h2>
            {!terminals.ok && <ErrorNotice error={terminals.error} />}
            {terminals.ok && terminals.data.length === 0 && <p className={styles.hint}>Nenhum terminal cadastrado.</p>}
            {terminals.ok && terminals.data.length > 0 && (
              <TerminalTable
                rows={terminals.data.map((terminal) => ({ ...terminal, series_text: seriesOf(terminal.id) }))}
                userId={user.userId}
                sellers={sellers?.ok ? sellers.data : []}
                permissions={{ approve: canApprove, block: canBlock, revoke: canRevoke }}
              />
            )}
          </section>
        )}

        {tab === "situacao" && counters && (
          <section className={styles.card}>
            <h2>Suri Contador</h2>
            {!counters.ok && <ErrorNotice error={counters.error} />}
            {counters.ok && counters.data.length > 0 && <CounterTable rows={counters.data} userId={user.userId} canRemove={canRevoke} />}
            {canApprove && hasBranches && (
              <>
                <p className={styles.hint}>
                  Ligar um celular: escolha a filial, diga onde ele fica e gere o código. Os números aparecem em Painel › Movimento da loja. Só números são
                  enviados, nunca a imagem.
                </p>
                <CounterLinkForm branches={branches.data} />
              </>
            )}
            {counters.ok && counters.data.length === 0 && !canApprove && <p className={styles.hint}>Nenhum celular ligado.</p>}
          </section>
        )}

        {tab === "situacao" && printServers && (
          <section className={styles.card}>
            <h2>Suri Impressão</h2>
            {!printServers.ok && <ErrorNotice error={printServers.error} />}
            {printServers.ok && printServers.data.length === 0 && (
              <p className={styles.hint}>
                Nenhum computador ainda. Ele aparece sozinho quando o Suri Impressão e um caixa que imprime por ele estão nas versões novas e com internet.
              </p>
            )}
            {printServers.ok && printServers.data.length > 0 && (
              <PrintServerTable rows={printServers.data} userId={user.userId} canRemove={canRevoke} />
            )}
          </section>
        )}
      </Tabs>
    </>
  );
}
