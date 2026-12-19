import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, can, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { accuracyText, dayText, FREQUENCY_LABELS, rulesText } from "./labels";
import { SampleCountTable, type SampleCountRow } from "./list";
import { type Options, ScheduleButtons, ScheduleForm, type ScheduleRow } from "./ui";

export const metadata: Metadata = { title: "Contagem por amostra · Suri" };

interface Tally {
  name: string;
  counted: number;
  matched: number;
}

interface Panel {
  options: Options;
  schedules: ScheduleRow[];
  counts: SampleCountRow[];
  accuracy: { counted: number; matched: number; branches: Tally[]; categories: Tally[] };
}

export default function SampleCountsPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando contagens...</p>}>
        <Content />
      </Suspense>
    </main>
  );
}

async function Content() {
  const user = await requireUser("/contagem");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando contagens...</p>}>
      <Data user={user} />
    </Shell>
  );
}

function TallyTable({ title, rows }: { title: string; rows: Tally[] }) {
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>{title}</th>
            <th>Itens contados</th>
            <th>Bateram</th>
            <th>Acuracidade</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((row) => (
            <tr key={row.name}>
              <td>{row.name}</td>
              <td>{row.counted.toLocaleString("pt-BR")}</td>
              <td>{row.matched.toLocaleString("pt-BR")}</td>
              <td>{accuracyText(row.matched, row.counted)}</td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

async function Data({ user }: { user: CurrentUser }) {
  if (!can(user, "stock.sample_schedule")) {
    return (
      <>
        <h1>Contagem por amostra</h1>
        <section className={styles.card}>
          <p>Você não tem permissão para agendar a contagem por amostra.</p>
        </section>
      </>
    );
  }
  const panel = await apiFetch<Panel>("/admin/sample-counts");
  if (!panel.ok) {
    redirectIfNeeded(panel.error, "/contagem");
    return (
      <>
        <h1>Contagem por amostra</h1>
        <ErrorNotice error={panel.error} />
      </>
    );
  }
  const { options, schedules, counts, accuracy } = panel.data;

  return (
    <>
      <h1>Contagem por amostra</h1>
      <p className={styles.hint}>
        Para medir a acuracidade do estoque sem parar a loja: agende a contagem de uma amostra de produtos, escolha quem
        conta e as regras que montam a lista. No dia, a lista aparece no Suri Equipe da pessoa, que conta com a câmera ou
        com um leitor, sem ver o saldo do sistema. A contagem não mexe no estoque: as diferenças vêm para cá, com o motivo
        de cada produto estar na amostra, e você decide se ajusta ou mantém.
      </p>

      <section className={styles.card}>
        <h2>Acuracidade dos últimos 30 dias</h2>
        {accuracy.counted === 0 ? (
          <p className={styles.hint}>Nenhum item contado ainda.</p>
        ) : (
          <>
            <p>
              <strong>{accuracyText(accuracy.matched, accuracy.counted)}</strong> — {accuracy.matched.toLocaleString("pt-BR")} de{" "}
              {accuracy.counted.toLocaleString("pt-BR")} itens contados bateram com o sistema.
            </p>
            <TallyTable title="Filial" rows={accuracy.branches} />
            <TallyTable title="Categoria" rows={accuracy.categories} />
          </>
        )}
      </section>

      <section className={styles.card}>
        <h2>Contagens</h2>
        {counts.length === 0 && <p className={styles.hint}>Nenhuma contagem gerada ainda.</p>}
        {counts.length > 0 && <SampleCountTable rows={counts} userId={user.userId} />}
      </section>

      <section className={styles.card}>
        <h2>Agendar contagem</h2>
        {options.branches.length === 0 ? (
          <p className={styles.hint}>Você não agenda contagem em nenhuma filial.</p>
        ) : (
          <ScheduleForm options={options} />
        )}
      </section>

      <section className={styles.card}>
        <h2>Agendamentos</h2>
        {schedules.length === 0 && <p className={styles.hint}>Nenhum agendamento ainda.</p>}
        {schedules.map((schedule) => (
          <details key={schedule.id}>
            <summary>
              <strong>{schedule.name}</strong> · {schedule.branchName} · {schedule.assigneeName} ·{" "}
              {FREQUENCY_LABELS[schedule.frequency] ?? schedule.frequency} ·{" "}
              {schedule.active ? `próxima em ${dayText(schedule.nextRunOn)}` : schedule.frequency === "once" ? "já gerada" : "pausado"}
            </summary>
            <div className={styles.stack}>
              <p className={styles.hint}>{rulesText(schedule.rules)}</p>
              <ScheduleButtons schedule={schedule} />
              <ScheduleForm options={options} schedule={schedule} />
            </div>
          </details>
        ))}
      </section>
    </>
  );
}
