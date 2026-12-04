import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Comparecimento · Suri" };

interface Report {
  day: string;
  branchId: string | null;
  branches: { id: string; name: string; hasLocation: boolean }[];
  present: { userId: string; name: string; first: string; last: string; count: number }[];
  absent: { userId: string; name: string }[];
}

type SearchParams = Promise<{ filial?: string; dia?: string }>;
const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/;
const DAY = /^\d{4}-\d{2}-\d{2}$/;

const hour = (iso: string) =>
  new Date(iso).toLocaleTimeString("pt-BR", { timeZone: "America/Sao_Paulo", hour: "2-digit", minute: "2-digit" });
const dayText = (day: string) => day.split("-").reverse().join("/");

export default function AttendancePage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando o comparecimento...</p>}>
        <AttendanceContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function AttendanceContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/comparecimento");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando o comparecimento...</p>}>
      <AttendanceData searchParams={searchParams} />
    </Shell>
  );
}

async function AttendanceData({ searchParams }: { searchParams: SearchParams }) {
  const params = await searchParams;
  const branch = typeof params.filial === "string" && UUID.test(params.filial) ? params.filial : "";
  const day = typeof params.dia === "string" && DAY.test(params.dia) ? params.dia : "";
  const query = new URLSearchParams({ ...(branch ? { branch } : {}), ...(day ? { day } : {}) });
  const result = await apiFetch<Report>(`/admin/attendance?${query.toString()}`);
  if (!result.ok) redirectIfNeeded(result.error, "/comparecimento");
  const data = result.ok ? result.data : null;
  const current = data?.branches.find((item) => item.id === data.branchId);

  return (
    <>
      <h1>Comparecimento</h1>
      <section className={styles.card}>
        <p className={styles.hint}>
          Presenças registradas pelo app Suri Equipe dentro da área da filial. Não é ponto: mostra quem esteve na loja
          no dia, sem saída nem horas trabalhadas. Em &quot;Sem presença&quot; entram os usuários ativos habilitados na
          filial, sem considerar escala ou folga.
        </p>
        {!result.ok && <ErrorNotice error={result.error} />}
        {data && (
          <>
            <form action="/comparecimento" className={styles.inline}>
              <label>
                Filial
                <select name="filial" defaultValue={data.branchId ?? ""}>
                  {data.branches.map((item) => (
                    <option key={item.id} value={item.id}>
                      {item.name}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                Dia
                <input type="date" name="dia" defaultValue={data.day} />
              </label>
              <button type="submit">Ver</button>
            </form>
            {current && !current.hasLocation && (
              <p className={styles.hint} role="status">
                Esta filial ainda não tem a localização cadastrada, então ninguém consegue registrar presença nela. Quem
                administra a estrutura define a localização em Empresas.
              </p>
            )}
            <h2>
              Presentes em {dayText(data.day)} ({data.present.length})
            </h2>
            {data.present.length === 0 ? (
              <p className={styles.hint}>Ninguém registrou presença nesta filial neste dia.</p>
            ) : (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Pessoa</th>
                      <th>Primeira presença</th>
                      <th>Última presença</th>
                      <th>Registros</th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.present.map((row) => (
                      <tr key={row.userId}>
                        <td>{row.name}</td>
                        <td>{hour(row.first)}</td>
                        <td>{row.count > 1 ? hour(row.last) : "—"}</td>
                        <td>{row.count}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
            <h2>Sem presença ({data.absent.length})</h2>
            {data.absent.length === 0 ? (
              <p className={styles.hint}>Todos os usuários ativos da filial registraram presença.</p>
            ) : (
              <ul>
                {data.absent.map((row) => (
                  <li key={row.userId}>{row.name}</li>
                ))}
              </ul>
            )}
          </>
        )}
      </section>
    </>
  );
}
