import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import { ReleaseActions } from "./ui";
import styles from "../../terminais/page.module.css";

export const metadata: Metadata = { title: "Versões · Suri" };

interface ReleaseRow {
  id: string;
  app: string;
  platform: string;
  app_version: string;
  size_bytes: string;
  sha256: string;
  notes: string | null;
  status: "test" | "general" | "withdrawn";
  created_at: string;
  released_at: string | null;
  withdrawn_at: string | null;
  terminals_on: number;
  applied: number;
  rolled_back: number;
}

const STATUS: Record<string, string> = {
  test: "Só terminais de teste",
  general: "Liberada para a rede",
  withdrawn: "Retirada",
};
const PLATFORM: Record<string, string> = { windows: "Windows", linux: "Linux", android: "Android" };
const APP: Record<string, string> = {
  pdv: "PDV",
  customer_display: "Tela do cliente",
  staff: "Suri Equipe",
  print_server: "Suri Impressão",
};
const DOWNLOAD: Record<string, string> = {
  customer_display: "Baixado pelo QR Code do PDV",
  staff: "Baixado pelo QR Code de Minha conta",
  print_server: "Baixado em Terminais; o app instalado se atualiza sozinho",
};
type SearchParams = Promise<{ dia?: string | string[] }>;
const DAY = /^\d{4}-\d{2}-\d{2}$/;
/** Dia (aaaa-mm-dd) no horário de Brasília. */
const dayOf = (value: string | Date) => new Date(value).toLocaleDateString("en-CA", { timeZone: "America/Sao_Paulo" });
const dayText = (day: string) => day.split("-").reverse().join("/");
const dateText = (value: string | null) =>
  value ? new Date(value).toLocaleString("pt-BR", { dateStyle: "short", timeStyle: "short", timeZone: "America/Sao_Paulo" }) : "";
const sizeText = (bytes: string) => `${(Number(bytes) / 1024 / 1024).toLocaleString("pt-BR", { maximumFractionDigits: 1 })} MB`;

export default function ReleasesPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando as versões...</p>}>
        <ReleasesContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ReleasesContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/plataforma/versoes");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando as versões...</p>}>
      <ReleasesData user={user} searchParams={searchParams} />
    </Shell>
  );
}

async function ReleasesData({ user, searchParams }: { user: CurrentUser; searchParams: SearchParams }) {
  if (!user.platformAdmin) {
    return (
      <>
        <h1>Versões dos aplicativos</h1>
        <section className={styles.card}>
          <p>Esta área é só do administrador da plataforma.</p>
        </section>
      </>
    );
  }
  const result = await apiFetch<ReleaseRow[]>("/platform/releases");
  if (!result.ok) redirectIfNeeded(result.error, "/plataforma/versoes");
  // Por padrão, só as versões publicadas hoje; "todas" mostra a lista inteira.
  const { dia } = await searchParams;
  const all = dia === "todas";
  const day = typeof dia === "string" && DAY.test(dia) ? dia : dayOf(new Date());
  const releases = result.ok ? result.data.filter((release) => all || dayOf(release.created_at) === day) : [];

  return (
    <>
      <div className={styles.header}>
        <h1>Versões dos aplicativos</h1>
        <Link href="/plataforma">Voltar para a plataforma</Link>
      </div>
      <section className={styles.card}>
        <p className={styles.hint}>
          Cada versão chega pelo CI, assinada, e vai primeiro só para os terminais marcados como teste (em Terminais, por
          cliente). Depois de conferida, libere para a rede. Os PDVs baixam sozinhos e aplicam depois do fechamento de
          caixa ou na próxima abertura; se a versão nova falhar, o PDV volta à anterior e aparece aqui em &quot;voltaram&quot;.
        </p>
        {!result.ok && <ErrorNotice error={result.error} />}
        <form method="get" className={styles.inline}>
          <label>
            Publicadas em
            <input type="date" name="dia" defaultValue={all ? "" : day} key={all ? "todas" : day} />
          </label>
          <button type="submit">Filtrar</button>
          {all ? <Link href="/plataforma/versoes">Só as de hoje</Link> : <Link href="/plataforma/versoes?dia=todas">Ver todas</Link>}
        </form>
        {result.ok && result.data.length === 0 && <p className={styles.hint}>Nenhuma versão publicada.</p>}
        {result.ok && result.data.length > 0 && releases.length === 0 && (
          <p className={styles.hint}>
            Nenhuma versão publicada em {dayText(day)}. <Link href="/plataforma/versoes?dia=todas">Ver todas</Link>.
          </p>
        )}
        {releases.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Versão</th>
                  <th>Situação</th>
                  <th>Terminais</th>
                  <th>Arquivo</th>
                  <th />
                </tr>
              </thead>
              <tbody>
                {releases.map((release) => (
                  <tr key={release.id}>
                    <td>
                      {release.app_version}
                      <small>
                        {APP[release.app] ?? release.app} · {PLATFORM[release.platform] ?? release.platform}
                      </small>
                      {release.notes && <small>{release.notes}</small>}
                    </td>
                    <td>
                      {STATUS[release.status]}
                      <small>Publicada em {dateText(release.created_at)}</small>
                      {release.released_at && <small>Liberada em {dateText(release.released_at)}</small>}
                      {release.withdrawn_at && <small>Retirada em {dateText(release.withdrawn_at)}</small>}
                    </td>
                    <td>
                      {release.app === "pdv" ? (
                        <>
                          {release.terminals_on} nesta versão
                          <small>{release.applied} aplicaram</small>
                        </>
                      ) : (
                        (DOWNLOAD[release.app] ?? "")
                      )}
                      {release.rolled_back > 0 && (
                        <small className={styles.warning}>{release.rolled_back} voltaram à versão anterior</small>
                      )}
                    </td>
                    <td>
                      {sizeText(release.size_bytes)}
                      <small title={release.sha256}>SHA-256 {release.sha256.slice(0, 12)}…</small>
                    </td>
                    <td>
                      {release.status !== "withdrawn" && (
                        <ReleaseActions id={release.id} status={release.status} version={release.app_version} />
                      )}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </section>
    </>
  );
}
