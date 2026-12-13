import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { periodLabel, type ScheduleConfig, shiftText } from "../format";
import { PersonForm, SettingForm, ShiftForm } from "../ui";

export const metadata: Metadata = { title: "Turnos e regras da escala · Suri" };

type SearchParams = Promise<Record<string, string | string[] | undefined>>;

export default function ScheduleSettingsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a escala...</p>}>
        <ScheduleSettingsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ScheduleSettingsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/escala/cadastros");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a escala...</p>}>
      <ScheduleSettingsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ScheduleSettingsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  if (!can(user, "schedule.manage")) {
    return (
      <>
        <h1>Turnos e regras da escala</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para cadastrar os turnos e as regras da escala.</p>
        </section>
      </>
    );
  }
  const raw = (await searchParams).filial;
  const branch = typeof raw === "string" && /^[0-9a-f-]{36}$/i.test(raw) ? raw : "";
  const result = await apiFetch<ScheduleConfig>(`/admin/schedule/config${branch ? `?branch=${branch}` : ""}`);
  if (!result.ok) redirectIfNeeded(result.error, "/escala/cadastros");
  const data = result.ok ? result.data : null;
  const roleName = (id: string) => data?.roles.find((role) => role.id === id)?.name ?? "";

  return (
    <>
      <h1>Turnos e regras da escala</h1>
      <p className={styles.hint}>
        O que a escala da filial usa para conferir: o horário da loja, quantas pessoas de cada perfil precisam estar presentes, os turnos de
        trabalho e a carga de cada pessoa.
      </p>
      {!result.ok && <ErrorNotice error={result.error} />}
      {data && data.branches.length > 1 && (
        <section className={styles.card}>
          <form method="get" className={styles.inline}>
            <label>
              Filial
              <select name="filial" defaultValue={data.branch.id}>
                {data.branches.map((item) => (
                  <option key={item.id} value={item.id}>
                    {item.name}
                  </option>
                ))}
              </select>
            </label>
            <button type="submit">Abrir</button>
          </form>
        </section>
      )}
      {data && (
        <>
          <section className={styles.card}>
            <h2>Regras de {data.branch.name}</h2>
            {!data.configured && <p className={styles.warning}>Esta filial ainda não gravou as regras: os valores abaixo são o padrão. Confira e grave.</p>}
            <SettingForm key={data.branch.id} config={data} />
          </section>

          <section className={styles.card}>
            <h2>Turnos</h2>
            {data.roles.length === 0 ? (
              <p className={styles.hint}>Cadastre os perfis da equipe antes de criar os turnos.</p>
            ) : (
              <details className={styles.reason} open={data.shifts.length === 0}>
                <summary>Novo turno</summary>
                <ShiftForm key={`novo-${data.shifts.length}`} branchId={data.branch.id} roles={data.roles} overlap={data.setting.overlap_minutes} />
              </details>
            )}
            {data.shifts.length === 0 && <p className={styles.hint}>Nenhum turno cadastrado ainda.</p>}
            {data.shifts.length > 0 && (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Perfil</th>
                      <th>Turno</th>
                      <th>Período</th>
                      <th>Horário</th>
                      <th></th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.shifts.map((shift) => (
                      <tr key={shift.id}>
                        <td>{shift.role_name}</td>
                        <td>
                          {shift.name} {!shift.is_active && <span className={`${styles.badge} ${styles.revoked}`}>Fora de uso</span>}
                        </td>
                        <td>{periodLabel(shift.period)}</td>
                        <td>{shiftText(shift)}</td>
                        <td>
                          <details className={styles.reason}>
                            <summary>Alterar</summary>
                            <ShiftForm branchId={data.branch.id} roles={data.roles} overlap={data.setting.overlap_minutes} shift={shift} />
                          </details>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>

          <section className={styles.card}>
            <h2>Equipe</h2>
            <p className={styles.hint}>
              A carga semanal é comparada com as horas escaladas de cada pessoa, e o turno preferido aparece na grade ao montar a escala. A
              preferência é só uma indicação.
            </p>
            {data.people.length === 0 ? (
              <p className={styles.hint}>Nenhuma pessoa ativa nesta filial.</p>
            ) : (
              <div className={styles.tableWrap}>
                <table>
                  <thead>
                    <tr>
                      <th>Pessoa</th>
                      <th>Perfis na filial</th>
                      <th>Carga e preferência</th>
                    </tr>
                  </thead>
                  <tbody>
                    {data.people.map((person) => (
                      <tr key={person.user_id}>
                        <td>{person.name}</td>
                        <td>{person.role_ids.map(roleName).filter(Boolean).join(", ") || <span className={styles.hint}>sem perfil</span>}</td>
                        <td>
                          <PersonForm key={`${person.user_id}-${person.weekly_minutes}-${person.preferred_period}`} branchId={data.branch.id} person={person} />
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </section>
        </>
      )}
    </>
  );
}
