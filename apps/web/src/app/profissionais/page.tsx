import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { ProfessionalForm, type ProfessionalRow } from "./ui";
import { NewEntry } from "../shell/new-entry";

export const metadata: Metadata = { title: "Profissionais da saúde · Suri" };

type SearchParams = Promise<{ busca?: string; inativos?: string; pacientes?: string }>;

/** Cliente das receitas do profissional (Pacientes). */
interface PatientRow {
  id: string;
  code: number;
  name: string;
  first_prescribed_at: string;
  last_prescribed_at: string;
  prescriptions: number;
}

const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const day = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

export default function ProfessionalsPage({ searchParams }: { searchParams: SearchParams }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando profissionais...</p>}>
        <ProfessionalsContent searchParams={searchParams} />
      </Suspense>
    </main>
  );
}

async function ProfessionalsContent({ searchParams }: { searchParams: SearchParams }) {
  const user = await requireUser("/profissionais");
  // O menu aparece assim que o usuário é conhecido; os dados da tela chegam em seguida.
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando profissionais...</p>}>
      <ProfessionalsData searchParams={searchParams} user={user} />
    </Shell>
  );
}

async function ProfessionalsData({ searchParams, user }: { searchParams: SearchParams; user: CurrentUser }) {
  const params = await searchParams;
  const search = (params.busca ?? "").trim().slice(0, 150);
  const inactive = params.inativos === "1";
  const canManage = can(user, "health_professionals.manage");
  // Pacientes são clientes: só para quem vê clientes.
  const canSeePatients = can(user, "customers.view") || can(user, "customers.manage");
  const patientsOf = canSeePatients && params.pacientes && UUID.test(params.pacientes) ? params.pacientes : null;

  if (!canManage && !can(user, "controlled.view")) {
    return (
      <>
        <h1>Profissionais da saúde</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para ver os profissionais da saúde.</p>
        </section>
      </>
    );
  }

  const query = new URLSearchParams();
  if (search) query.set("busca", search);
  if (inactive) query.set("inativos", "1");
  const [result, patients] = await Promise.all([
    apiFetch<ProfessionalRow[]>(`/admin/health-professionals?${query.toString()}`),
    patientsOf ? apiFetch<PatientRow[]>(`/admin/health-professionals/${patientsOf}/patients`) : null,
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/profissionais");
  const rows = result.ok ? result.data : [];
  const chosen = rows.find((row) => row.id === patientsOf);
  const backQuery = query.toString();

  return (
    <>
      <h1>Profissionais da saúde</h1>
      <p className={styles.hint}>
        Prescritores da rede. O caixa busca por nome ou número no conselho ao lançar a receita do controlado, e pode
        cadastrar na hora quem ainda não está aqui. O mesmo conselho, número e UF não se repete.
      </p>
      {canManage && (
        <NewEntry label="Novo profissional">
          <section className={styles.card}>
            <h2>Novo profissional</h2>
            <ProfessionalForm />
          </section>
        </NewEntry>
      )}
      {patients && (
        <section className={styles.card}>
          <h2>Pacientes{chosen ? ` de ${chosen.name}` : ""}</h2>
          <p className={styles.hint}>
            Clientes das receitas de controlado deste profissional, ligados sozinhos na venda.{" "}
            <Link href={`/profissionais${backQuery ? `?${backQuery}` : ""}`}>Fechar</Link>
          </p>
          {!patients.ok && <ErrorNotice error={patients.error} />}
          {patients.ok && patients.data.length === 0 && <p className={styles.hint}>Nenhum paciente ainda.</p>}
          {patients.ok && patients.data.length > 0 && (
            <div className={styles.tableWrap}>
              <table>
                <thead>
                  <tr>
                    <th>Cliente</th>
                    <th>Receitas</th>
                    <th>Primeira</th>
                    <th>Última</th>
                  </tr>
                </thead>
                <tbody>
                  {patients.data.map((row) => (
                    <tr key={row.id}>
                      <td>
                        <Link href={`/clientes/${row.id}?aba=medicos`}>
                          {row.code} · {row.name}
                        </Link>
                      </td>
                      <td>{row.prescriptions}</td>
                      <td>{day(row.first_prescribed_at)}</td>
                      <td>{day(row.last_prescribed_at)}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </section>
      )}
      <section className={styles.card}>
        <form className={styles.inline} method="get">
          <label>
            Buscar por nome ou número
            <input name="busca" defaultValue={search} maxLength={150} />
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="inativos" value="1" defaultChecked={inactive} />
            Mostrar inativos
          </label>
          <button type="submit">Buscar</button>
        </form>
        {!result.ok && <ErrorNotice error={result.error} />}
        {result.ok && rows.length === 0 && (
          <p className={styles.hint}>{search ? "Nenhum profissional encontrado." : "Nenhum profissional cadastrado."}</p>
        )}
        {rows.length > 0 && (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>Nome</th>
                  <th>Registro</th>
                  <th>Especialidade</th>
                  <th>Situação</th>
                  {canSeePatients && <th />}
                  {canManage && <th />}
                </tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <tr key={row.id}>
                    <td>{row.name}</td>
                    <td>
                      {row.council} {row.registration}/{row.state}
                    </td>
                    <td>{row.specialty ?? "—"}</td>
                    <td>{row.active ? "Ativo" : "Inativo"}</td>
                    {canSeePatients && (
                      <td>
                        <Link href={`/profissionais?${new URLSearchParams([...query, ["pacientes", row.id]]).toString()}`}>
                          Pacientes
                        </Link>
                      </td>
                    )}
                    {canManage && (
                      <td>
                        <details>
                          <summary>Editar</summary>
                          <ProfessionalForm row={row} />
                        </details>
                      </td>
                    )}
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
        {rows.length === 500 && <p className={styles.hint}>Mostrando os 500 primeiros. Refine a busca.</p>}
      </section>
    </>
  );
}
