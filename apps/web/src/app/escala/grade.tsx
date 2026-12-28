"use client";

import { useEffect, useMemo, useRef, useState, useTransition } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import base from "../terminais/page.module.css";
import { copyScheduleWeek, type GridResult, publishSchedule, setScheduleDay, setScheduleEntry } from "./actions";
import {
  addDays, breakName, coverageRange, dayLabel, dayMonth, durationText, type EntryKind, type GridDay, type GridEntry, type GridWarning, KIND_LABEL, KIND_SHORT, monthStart,
  PERIOD_SHORT, periodLabel, type ScheduleGrid, type SchedulePerson, type Shift, timeToMinutes, WARNING_GROUPS, warningText, WEEKDAY_SHORT,
} from "./format";
import styles from "./grade.module.css";

type Tool = "edit" | "clear" | Exclude<EntryKind, "work"> | `shift:${string}`;

const key = (userId: string, date: string) => `${userId}|${date}`;
const classOf = (entry: GridEntry) => (entry.kind === "work" ? styles[entry.period ?? "morning"] : styles[entry.kind]);

/** A grade da escala: clicar em uma célula aplica a ferramenta escolhida (um turno, folga...) ou abre o editor do dia. */
export function GridBoard({ grid, view, month, today }: { grid: ScheduleGrid; view: "semana" | "mes"; month: string; today: string }) {
  const [tool, setTool] = useState<Tool>("edit");
  const [editing, setEditing] = useState<{ person: SchedulePerson; date: string } | null>(null);
  // O dia detalhado começa em hoje, quando hoje está no período; senão, no primeiro dia do mês ou da semana.
  const [selectedDay, setSelectedDay] = useState(
    () => (grid.days.find((item) => item.date === today) ?? grid.days.find((item) => item.date === month) ?? grid.days[0]).date,
  );
  const [error, setError] = useState<ApiError | undefined>();
  const [done, setDone] = useState("");
  const [pending, startTransition] = useTransition();
  const compact = view === "mes";
  const branch = grid.branch.id;
  const day = grid.days.find((item) => item.date === selectedDay) ?? grid.days[0];

  const entries = useMemo(() => new Map(grid.entries.map((entry) => [key(entry.user_id, entry.date), entry])), [grid.entries]);
  const shifts = useMemo(() => new Map(grid.shifts.map((shift) => [shift.id, shift])), [grid.shifts]);
  const personName = (id: string) => grid.people.find((person) => person.user_id === id)?.name ?? "Pessoa fora da filial";
  const roleName = (id: string) => grid.roles.find((role) => role.id === id)?.name ?? "Perfil";

  // Cada pessoa aparece no primeiro perfil dela que tem turno ou piso; quem não tem perfil vai para o fim.
  const groups = useMemo(() => {
    const used = new Set([...grid.shifts.map((shift) => shift.role_id), ...grid.setting.floors.map((floor) => floor.roleId)]);
    const byRole = new Map<string, SchedulePerson[]>();
    for (const person of grid.people) {
      const role = person.role_ids.find((id) => used.has(id)) ?? person.role_ids[0] ?? "";
      byRole.set(role, [...(byRole.get(role) ?? []), person]);
    }
    return [...byRole.entries()]
      .map(([roleId, people]) => ({ roleId, name: roleId ? (grid.roles.find((role) => role.id === roleId)?.name ?? "Perfil") : "Sem perfil", people }))
      .sort((one, other) => Number(!one.roleId) - Number(!other.roleId) || one.name.localeCompare(other.name, "pt-BR"));
  }, [grid.people, grid.roles, grid.shifts, grid.setting.floors]);

  const dayFlags = useMemo(() => {
    const count = new Map<string, number>();
    for (const warning of grid.warnings) if ("date" in warning) count.set(warning.date, (count.get(warning.date) ?? 0) + 1);
    return count;
  }, [grid.warnings]);

  const run = (call: () => Promise<GridResult & { people?: number }>, message = "") =>
    startTransition(async () => {
      setError(undefined);
      setDone("");
      const result = await call();
      if (result.error) setError(result.error);
      else if (result.people !== undefined) {
        setDone(result.people === 0 ? "Escala publicada. Ninguém teve mudança." : `Escala publicada. ${result.people === 1 ? "1 pessoa teve mudança e recebe" : `${result.people} pessoas tiveram mudança e recebem`} o aviso no Suri Equipe.`);
      } else setDone(result.copied === undefined ? message : `${result.copied} lançamento(s) copiado(s).`);
    });
  const pendingDays = grid.publication.pending;
  const publish = () => {
    const period = `${dayMonth(grid.from)} a ${dayMonth(grid.to)}`;
    if (!window.confirm(`Publicar a escala de ${period}? A equipe passa a ver este período no Suri Equipe, e quem teve mudança recebe um aviso.`)) return;
    run(() => publishSchedule(branch, grid.from, grid.to));
  };

  const clickCell = (person: SchedulePerson, date: string) => {
    if (tool === "edit") return setEditing({ person, date });
    const data: Record<string, unknown> = tool.startsWith("shift:") ? { kind: "work", shiftId: tool.slice(6) } : { kind: tool };
    run(() => setScheduleEntry(branch, person.user_id, date, data));
  };

  const activeShifts = grid.shifts.filter((shift) => shift.is_active);
  const weekHours = (person: SchedulePerson) => grid.hours.find((row) => row.user_id === person.user_id && row.week === grid.from);
  const hoursWarned = (person: SchedulePerson) => grid.warnings.some((warning) => warning.type === "hours" && warning.user_id === person.user_id && warning.week === grid.from);
  const sundaysOff = (person: SchedulePerson) => grid.sundays.find((row) => row.user_id === person.user_id && row.month === monthStart(month));

  return (
    <>
      <section className={base.card}>
        <div className={styles.nav}>
          <p className={pendingDays > 0 ? base.warning : base.hint} role="status">
            {pendingDays > 0
              ? `${pendingDays} ${pendingDays === 1 ? "dia alterado" : "dias alterados"} que a equipe ainda não vê.`
              : grid.publication.last_at
                ? "Tudo deste período está publicado."
                : "Nada lançado neste período ainda."}
            {grid.publication.last_at &&
              ` Última publicação em ${new Date(grid.publication.last_at).toLocaleString("pt-BR", { timeZone: "America/Sao_Paulo", dateStyle: "short", timeStyle: "short" })}.`}
          </p>
          <button type="button" disabled={pending || pendingDays === 0} onClick={publish}>
            Publicar este período
          </button>
        </div>
      </section>

      <section className={base.card}>
        <div className={styles.toolGroup} role="group" aria-label="O que o clique na grade faz">
          <span className={styles.toolLabel}>Clicar em um dia:</span>
          <ToolButton tool="edit" current={tool} onPick={setTool}>
            Abrir e editar
          </ToolButton>
          {activeShifts.map((shift) => (
            <ToolButton key={shift.id} tool={`shift:${shift.id}`} current={tool} onPick={setTool} title={`${shift.role_name} · ${shift.start_time} às ${shift.end_time}`}>
              {shift.name} <small>({shift.role_name})</small>
            </ToolButton>
          ))}
          <ToolButton tool="off" current={tool} onPick={setTool}>
            Folga
          </ToolButton>
          <ToolButton tool="vacation" current={tool} onPick={setTool}>
            Férias
          </ToolButton>
          <ToolButton tool="sick" current={tool} onPick={setTool}>
            Atestado
          </ToolButton>
          <ToolButton tool="clear" current={tool} onPick={setTool}>
            Apagar
          </ToolButton>
        </div>
        <p className={base.hint}>
          {tool === "edit"
            ? "Clique no dia de uma pessoa para escolher o turno e ajustar o horário e o almoço daquele dia."
            : "Clique nos dias para aplicar. Para ajustar o horário ou o almoço de um dia, volte para “Abrir e editar”."}
          {activeShifts.length === 0 && " Ainda não há turnos: cadastre em Escala › Turnos e regras."}
        </p>
        <ErrorNotice error={error} />
        {done && <p role="status">{done}</p>}

        <div className={`${styles.gridWrap} ${pending ? styles.busy : ""}`} aria-busy={pending}>
          <table className={`${styles.grid} ${compact ? styles.compact : ""}`}>
            <thead>
              <tr>
                <th className={styles.name}>Pessoa</th>
                {grid.days.map((item) => (
                  <th
                    key={item.date}
                    className={[
                      item.closed ? styles.closed : item.weekday === 0 ? styles.sunday : "",
                      item.date === day.date ? styles.daySelected : "",
                      compact && item.date.slice(0, 7) !== month.slice(0, 7) ? styles.outsideMonth : "",
                    ].join(" ")}
                  >
                    <button
                      type="button"
                      className={styles.dayHead}
                      onClick={() => setSelectedDay(item.date)}
                      title={`${dayLabel(item.date)}${item.note ? ` · ${item.note}` : ""}${item.closed ? " · loja fechada" : ` · ${item.open} às ${item.close}`}`}
                      aria-label={`Ver o dia ${dayLabel(item.date)}`}
                    >
                      <span>{compact ? WEEKDAY_SHORT[item.weekday].slice(0, 1) : WEEKDAY_SHORT[item.weekday]}</span>
                      <small>{compact ? item.date.slice(8, 10) : dayMonth(item.date)}</small>
                      {dayFlags.has(item.date) && <span className={styles.flag}>{dayFlags.get(item.date)}</span>}
                    </button>
                  </th>
                ))}
                <th className={styles.total}>{compact ? "Domingos de folga" : "Horas da semana"}</th>
              </tr>
            </thead>
            <tbody>
              {grid.people.length === 0 && (
                <tr>
                  <td className={styles.name} colSpan={grid.days.length + 2}>
                    Nenhuma pessoa ativa nesta filial.
                  </td>
                </tr>
              )}
              {groups.map((group) => (
                <RoleRows key={group.roleId || "sem"} name={group.name} span={grid.days.length + 2}>
                  {group.people.map((person) => {
                    const hours = weekHours(person);
                    const sundays = sundaysOff(person);
                    return (
                      <tr key={person.user_id}>
                        <th scope="row" className={styles.name}>
                          {person.name}
                          <small>
                            {person.weekly_minutes ? durationText(person.weekly_minutes) : "sem carga"}
                            {person.preferred_period ? ` · prefere ${periodLabel(person.preferred_period).toLowerCase()}` : ""}
                          </small>
                        </th>
                        {grid.days.map((item) => {
                          const entry = entries.get(key(person.user_id, item.date));
                          return (
                            <td key={item.date} className={entry ? classOf(entry) : item.closed ? styles.closed : ""}>
                              <button
                                type="button"
                                className={styles.cell}
                                disabled={pending}
                                onClick={() => clickCell(person, item.date)}
                                aria-label={`${person.name}, ${dayLabel(item.date)}: ${entry ? cellTitle(entry, shifts) : "sem lançamento"}`}
                                title={entry ? cellTitle(entry, shifts) : undefined}
                              >
                                {entry && <CellText entry={entry} shifts={shifts} compact={compact} />}
                              </button>
                            </td>
                          );
                        })}
                        <td className={styles.total}>
                          {compact ? (
                            sundays ? (
                              <span className={sundays.off < grid.setting.min_sundays_off ? styles.totalWarn : ""}>{sundays.off}</span>
                            ) : (
                              "—"
                            )
                          ) : (
                            <span className={hoursWarned(person) ? styles.totalWarn : ""}>
                              {durationText(hours?.minutes ?? 0)}
                              {person.weekly_minutes ? ` de ${durationText(person.weekly_minutes)}` : ""}
                            </span>
                          )}
                        </td>
                      </tr>
                    );
                  })}
                </RoleRows>
              ))}
            </tbody>
          </table>
        </div>
        <div className={styles.legend}>
          <span>
            <span className={styles.morning}>M</span>manhã
          </span>
          <span>
            <span className={styles.afternoon}>T</span>tarde
          </span>
          <span>
            <span className={styles.night}>N</span>noite
          </span>
          <span>
            <span className={styles.off}>F</span>folga
          </span>
          <span>
            <span className={styles.vacation}>Fé</span>férias
          </span>
          <span>
            <span className={styles.sick}>At</span>atestado
          </span>
          <span>
            <span className={styles.pref}>•</span>fora do turno preferido
          </span>
          <span>
            <span className={styles.flag}>2</span>avisos do dia
          </span>
        </div>
      </section>

      <section className={base.card}>
        <h2>Conferência</h2>
        {grid.warnings.length === 0 ? (
          <p className={styles.allGood}>Nenhum aviso neste período.</p>
        ) : (
          <>
            <p className={base.hint}>Os avisos não impedem de gravar: servem para você decidir.</p>
            <div className={styles.warnings}>
              {WARNING_GROUPS.map((group) => {
                const list = warningLines(grid.warnings.filter((warning) => group.types.includes(warning.type)), personName, roleName);
                if (list.length === 0) return null;
                return (
                  <div key={group.title} className={styles.warnGroup}>
                    <h3>
                      {group.title} ({list.length})
                    </h3>
                    <ul>
                      {list.slice(0, 12).map((line, index) => (
                        <li key={index}>{line}</li>
                      ))}
                      {list.length > 12 && <li>e mais {list.length - 12}.</li>}
                    </ul>
                  </div>
                );
              })}
            </div>
          </>
        )}
      </section>

      <DayPanel key={day.date} grid={grid} day={day} roleName={roleName} personName={personName} pending={pending} run={run} />

      {!compact && <CopyWeek grid={grid} pending={pending} run={run} />}

      {editing && (
        <EntryDialog
          key={key(editing.person.user_id, editing.date)}
          grid={grid}
          person={editing.person}
          date={editing.date}
          entry={entries.get(key(editing.person.user_id, editing.date))}
          onClose={() => setEditing(null)}
          onSave={(data) => {
            const target = editing;
            setEditing(null);
            run(() => setScheduleEntry(branch, target.person.user_id, target.date, data));
          }}
        />
      )}
    </>
  );
}

/** Os avisos em linhas; as faixas do mesmo dia e perfil ficam juntas em uma linha só. */
function warningLines(list: GridWarning[], personName: (id: string) => string, roleName: (id: string) => string): string[] {
  const lines = new Map<string, string>();
  list.forEach((warning, index) => {
    if (warning.type !== "coverage" && warning.type !== "break") return void lines.set(String(index), warningText(warning, personName, roleName));
    const id = `${warning.type}|${warning.date}|${warning.role_id}`;
    const range = coverageRange(warning);
    const before = lines.get(id);
    lines.set(id, before ? `${before.slice(0, -1)}; ${range}.` : warningText(warning, personName, roleName));
  });
  return [...lines.values()];
}

function ToolButton({ tool, current, onPick, title, children }: { tool: Tool; current: Tool; onPick: (tool: Tool) => void; title?: string; children: React.ReactNode }) {
  return (
    <button type="button" className={styles.tool} aria-pressed={tool === current} title={title} onClick={() => onPick(tool)}>
      {children}
    </button>
  );
}

function RoleRows({ name, span, children }: { name: string; span: number; children: React.ReactNode }) {
  return (
    <>
      <tr className={styles.roleRow}>
        <th colSpan={span}>{name}</th>
      </tr>
      {children}
    </>
  );
}

function cellTitle(entry: GridEntry, shifts: Map<string, Shift>): string {
  if (entry.kind !== "work") return KIND_LABEL[entry.kind];
  const name = entry.shift_id ? (shifts.get(entry.shift_id)?.name ?? "Turno") : "Horário próprio";
  const rest = entry.break_minutes > 0 ? `, ${breakName(entry.break_minutes)} de ${entry.break_minutes} min às ${entry.break_start}` : "";
  return `${name}, ${entry.start_time} às ${entry.end_time}${rest}${entry.off_preference ? " (fora do turno preferido)" : ""}`;
}

function CellText({ entry, shifts, compact }: { entry: GridEntry; shifts: Map<string, Shift>; compact: boolean }) {
  if (entry.kind !== "work") return <span>{compact ? KIND_SHORT[entry.kind] : KIND_LABEL[entry.kind]}</span>;
  const pref = entry.off_preference ? <span className={styles.pref}> •</span> : null;
  if (compact) {
    return (
      <span>
        {PERIOD_SHORT[entry.period ?? "morning"]}
        {pref}
      </span>
    );
  }
  return (
    <>
      <strong>
        {entry.shift_id ? (shifts.get(entry.shift_id)?.name ?? "Turno") : "Próprio"}
        {pref}
      </strong>
      <span>
        {entry.start_time}–{entry.end_time}
      </span>
      {entry.break_minutes > 0 && (
        <small>
          {breakName(entry.break_minutes)} {entry.break_start}
        </small>
      )}
    </>
  );
}

type Run = (call: () => Promise<GridResult>, message?: string) => void;

/** O dia escolhido em régua de horas: quem está, o almoço de cada um e onde o piso fica descoberto. */
function DayPanel({ grid, day, roleName, personName, pending, run }: {
  grid: ScheduleGrid; day: GridDay; roleName: (id: string) => string; personName: (id: string) => string; pending: boolean; run: Run;
}) {
  const work = grid.entries.filter((entry) => entry.date === day.date && entry.kind === "work");
  const [closed, setClosed] = useState(day.closed);
  const [open, setOpen] = useState(day.open ?? "08:00");
  const [close, setClose] = useState(day.close ?? "22:00");
  const [note, setNote] = useState(day.note ?? "");

  const times = [...work.flatMap((entry) => [timeToMinutes(entry.start_time as string), timeToMinutes(entry.end_time as string)])];
  if (day.open && day.close) times.push(timeToMinutes(day.open), timeToMinutes(day.close));
  const start = Math.floor(Math.min(...(times.length ? times : [480])) / 60) * 60;
  const end = Math.ceil(Math.max(...(times.length ? times : [1320])) / 60) * 60;
  const span = Math.max(60, end - start);
  const place = (from: number, to: number) => ({ left: `${((from - start) / span) * 100}%`, width: `${(Math.max(0, to - from) / span) * 100}%` });
  const marks = Array.from({ length: Math.floor(span / 60) + 1 }, (_, index) => start + index * 60).filter((_, index, list) => list.length <= 12 || index % 2 === 0);
  const roles = [...new Set([...grid.setting.floors.map((floor) => floor.roleId), ...work.map((entry) => entry.role_id as string)])];
  const capacityRoles = new Set(grid.setting.coupon_capacity.map((item) => item.roleId));
  const demand = grid.demand.filter((row) => row.date === day.date && row.hour * 60 >= start && row.hour * 60 < end);

  return (
    <section className={base.card}>
      <h2>
        {dayLabel(day.date)}
        {day.note ? ` · ${day.note}` : ""}
      </h2>
      <p className={base.hint}>
        {day.closed ? "Loja fechada neste dia." : `Loja aberta das ${day.open} às ${day.close}.`}
        {day.special && " Dia especial."} Clique no cabeçalho de outro dia da grade para vê-lo aqui.
      </p>
      {work.length === 0 ? (
        <p className={base.hint}>Ninguém escalado para trabalhar neste dia.</p>
      ) : (
        <div className={styles.timeline}>
          <div className={styles.lane}>
            <span />
            <div className={styles.ruler}>
              {marks.map((mark) => (
                <span key={mark} style={{ left: `${((mark - start) / span) * 100}%` }}>
                  {String(mark / 60).padStart(2, "0")}h
                </span>
              ))}
            </div>
          </div>
          {demand.length > 0 && (
            <div className={styles.lane}>
              <span title="Cupons esperados em cada hora, pela meta do mês ou pela média das últimas semanas">Cupons por hora</span>
              <div className={styles.ruler}>
                {demand.map((row) => (
                  <span
                    key={row.hour}
                    style={{ left: `${((row.hour * 60 + 30 - start) / span) * 100}%` }}
                    title={`${String(row.hour).padStart(2, "0")}h: ${row.coupons} cupons${row.roles.map((role) => ` · ${roleName(role.role_id)}: ${role.people}`).join("")}`}
                  >
                    {Math.round(row.coupons)}
                  </span>
                ))}
              </div>
            </div>
          )}
          {roles.map((roleId) => {
            const floors = grid.setting.floors.filter((floor) => floor.roleId === roleId);
            const gaps = grid.warnings.filter((warning) => (warning.type === "coverage" || warning.type === "break") && warning.date === day.date && warning.role_id === roleId);
            return (
              <div key={roleId} className={styles.timeline}>
                <div className={styles.lane}>
                  <span className={styles.laneRole}>{roleName(roleId)}</span>
                  {(floors.length > 0 || capacityRoles.has(roleId)) && !day.closed ? (
                    <div className={styles.track} title="Verde: piso atendido. Vermelho: falta gente. Laranja: falta por causa do almoço.">
                      {floors.map((floor, index) => (
                        <span key={index} className={styles.need} style={place(Math.max(start, timeToMinutes(floor.from)), Math.min(end, timeToMinutes(floor.to)))} />
                      ))}
                      {gaps.map((warning, index) =>
                        warning.type === "coverage" || warning.type === "break" ? (
                          <span
                            key={index}
                            className={`${styles.gap} ${warning.type === "break" ? styles.gapBreak : ""}`}
                            style={place(timeToMinutes(warning.from), timeToMinutes(warning.to))}
                            title={coverageRange(warning)}
                          />
                        ) : null,
                      )}
                    </div>
                  ) : (
                    <span className={base.hint}>sem piso nem capacidade</span>
                  )}
                </div>
                {work
                  .filter((entry) => entry.role_id === roleId)
                  .map((entry) => {
                    const from = timeToMinutes(entry.start_time as string);
                    const to = timeToMinutes(entry.end_time as string);
                    const rest = entry.break_start ? timeToMinutes(entry.break_start) : 0;
                    return (
                      <div key={entry.user_id} className={styles.lane}>
                        <span>{personName(entry.user_id)}</span>
                        <div className={styles.track}>
                          <span className={`${styles.bar} ${classOf(entry)}`} style={place(from, to)}>
                            {entry.start_time}–{entry.end_time}
                          </span>
                          {entry.break_minutes > 0 && (
                            <span
                              className={styles.lunch}
                              style={place(rest, rest + entry.break_minutes)}
                              title={`${breakName(entry.break_minutes)} de ${entry.break_minutes} min às ${entry.break_start}`}
                            />
                          )}
                        </div>
                      </div>
                    );
                  })}
              </div>
            );
          })}
          <div className={styles.legend}>
            <span>
              <span className={styles.need} />
              piso atendido
            </span>
            <span>
              <span className={styles.gap} />
              falta gente
            </span>
            <span>
              <span className={`${styles.gap} ${styles.gapBreak}`} />
              falta por causa do almoço
            </span>
          </div>
        </div>
      )}

      <details className={base.reason}>
        <summary>Dia especial (feriado ou horário diferente)</summary>
        <form
          className={base.stack}
          onSubmit={(event) => {
            event.preventDefault();
            run(() => setScheduleDay(grid.branch.id, day.date, closed ? { closed: true, note } : { closed: false, open, close, note }), "Dia especial gravado.");
          }}
        >
          <label className={base.check}>
            <input type="checkbox" checked={closed} onChange={(event) => setClosed(event.target.checked)} />
            Loja fechada neste dia
          </label>
          <div className={base.inline}>
            {!closed && (
              <>
                <label>
                  Abre
                  <input type="time" required value={open} onChange={(event) => setOpen(event.target.value)} />
                </label>
                <label>
                  Fecha
                  <input type="time" required value={close} onChange={(event) => setClose(event.target.value)} />
                </label>
              </>
            )}
            <label>
              Descrição
              <input maxLength={60} placeholder="Feriado" value={note} onChange={(event) => setNote(event.target.value)} />
            </label>
          </div>
          <div className={base.inline}>
            <button type="submit" disabled={pending}>
              Gravar o dia especial
            </button>
            {day.special && (
              <button type="button" disabled={pending} onClick={() => run(() => setScheduleDay(grid.branch.id, day.date, { clear: true }), "O dia voltou ao horário normal.")}>
                Voltar ao horário normal
              </button>
            )}
          </div>
        </form>
      </details>
    </section>
  );
}

/** Repete a semana aberta nas semanas seguintes. */
function CopyWeek({ grid, pending, run }: { grid: ScheduleGrid; pending: boolean; run: Run }) {
  const [weeks, setWeeks] = useState("1");
  const count = Math.min(8, Math.max(1, Number(weeks) || 1));
  return (
    <section className={base.card}>
      <h2>Repetir esta semana</h2>
      <form
        className={base.inline}
        onSubmit={(event) => {
          event.preventDefault();
          const last = addDays(grid.from, count * 7 + 6);
          if (!window.confirm(`Copiar a semana de ${dayMonth(grid.from)} para as semanas até ${dayMonth(last)}? O trabalho e as folgas que já estiverem lá serão substituídos.`)) return;
          run(() => copyScheduleWeek(grid.branch.id, grid.from, addDays(grid.from, 7), count));
        }}
      >
        <label>
          Copiar para as próximas
          <select value={weeks} onChange={(event) => setWeeks(event.target.value)}>
            {[1, 2, 3, 4, 5, 6, 7, 8].map((value) => (
              <option key={value} value={value}>
                {value} {value === 1 ? "semana" : "semanas"}
              </option>
            ))}
          </select>
        </label>
        <button type="submit" disabled={pending}>
          Copiar
        </button>
      </form>
      <p className={base.hint}>Leva o trabalho e as folgas. Férias e atestados não são copiados, e os que já estão nas semanas de destino ficam como estão.</p>
    </section>
  );
}

/** Editor do dia de uma pessoa: tipo, turno, horário e o intervalo daquele dia. */
function EntryDialog({ grid, person, date, entry, onClose, onSave }: {
  grid: ScheduleGrid; person: SchedulePerson; date: string; entry?: GridEntry; onClose: () => void; onSave: (data: Record<string, unknown>) => void;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  // Primeiro os turnos dos perfis da pessoa.
  const options = useMemo(() => {
    const usable = grid.shifts.filter((shift) => shift.is_active || shift.id === entry?.shift_id);
    return [...usable.filter((shift) => person.role_ids.includes(shift.role_id)), ...usable.filter((shift) => !person.role_ids.includes(shift.role_id))];
  }, [grid.shifts, person.role_ids, entry?.shift_id]);
  const first = options[0];
  const [kind, setKind] = useState<EntryKind>(entry?.kind ?? "work");
  const [shiftId, setShiftId] = useState(entry?.kind === "work" ? (entry.shift_id ?? "") : (first?.id ?? ""));
  const [roleId, setRoleId] = useState(entry?.role_id ?? first?.role_id ?? person.role_ids[0] ?? grid.roles[0]?.id ?? "");
  const [start, setStart] = useState(entry?.start_time ?? first?.start_time ?? "08:00");
  const [end, setEnd] = useState(entry?.end_time ?? first?.end_time ?? "14:00");
  const [rest, setRest] = useState(String(entry?.kind === "work" ? entry.break_minutes : (first?.break_minutes ?? 0)));
  const [restAt, setRestAt] = useState(entry?.break_start ?? first?.break_start ?? "");

  useEffect(() => {
    const dialog = ref.current;
    if (dialog && !dialog.open) dialog.showModal();
  }, []);

  const pickShift = (id: string) => {
    setShiftId(id);
    const shift = grid.shifts.find((item) => item.id === id);
    if (!shift) return;
    setRoleId(shift.role_id);
    setStart(shift.start_time);
    setEnd(shift.end_time);
    setRest(String(shift.break_minutes));
    setRestAt(shift.break_start ?? "");
  };
  const withRest = Number(rest) > 0;
  const save = () =>
    onSave(
      kind === "work"
        ? { kind, shiftId: shiftId || null, roleId, startTime: start, endTime: end, breakMinutes: Number(rest) || 0, breakStart: withRest ? restAt : null }
        : { kind },
    );

  return (
    <dialog ref={ref} className={styles.dialog} onClose={onClose} aria-label={`${person.name}, ${dayLabel(date)}`}>
      <h3>
        {person.name} · {dayLabel(date)}
      </h3>
      <form
        className={base.stack}
        onSubmit={(event) => {
          event.preventDefault();
          save();
        }}
      >
        <label>
          O que a pessoa faz neste dia
          <select value={kind} onChange={(event) => setKind(event.target.value as EntryKind)}>
            {(Object.keys(KIND_LABEL) as EntryKind[]).map((code) => (
              <option key={code} value={code}>
                {KIND_LABEL[code]}
              </option>
            ))}
          </select>
        </label>
        {kind === "work" && (
          <>
            <label>
              Turno
              <select value={shiftId} onChange={(event) => pickShift(event.target.value)}>
                {options.map((shift) => (
                  <option key={shift.id} value={shift.id}>
                    {shift.name} ({shift.role_name}) · {shift.start_time} às {shift.end_time}
                  </option>
                ))}
                <option value="">Horário próprio, sem turno</option>
              </select>
            </label>
            {shiftId === "" && (
              <label>
                Perfil em que trabalha
                <select value={roleId} onChange={(event) => setRoleId(event.target.value)}>
                  {grid.roles.map((role) => (
                    <option key={role.id} value={role.id}>
                      {role.name}
                    </option>
                  ))}
                </select>
              </label>
            )}
            <div className={base.inline}>
              <label>
                Começa
                <input type="time" required value={start} onChange={(event) => setStart(event.target.value)} />
              </label>
              <label>
                Termina
                <input type="time" required value={end} onChange={(event) => setEnd(event.target.value)} />
              </label>
            </div>
            <div className={base.inline}>
              <label>
                Intervalo (minutos)
                <input type="number" required min={0} max={180} style={{ width: "6rem" }} value={rest} onChange={(event) => setRest(event.target.value)} />
              </label>
              {withRest && (
                <label>
                  {Number(rest) >= 30 ? "Almoço às" : "Descanso às"}
                  <input type="time" required value={restAt} onChange={(event) => setRestAt(event.target.value)} />
                </label>
              )}
            </div>
            {person.preferred_period && <p className={base.hint}>Turno preferido: {periodLabel(person.preferred_period).toLowerCase()}.</p>}
          </>
        )}
        <div className={base.inline}>
          <button type="submit">Gravar</button>
          {entry && (
            <button type="button" className={base.danger} onClick={() => onSave({ kind: "clear" })}>
              Apagar o lançamento
            </button>
          )}
          <button type="button" onClick={() => ref.current?.close()}>
            Cancelar
          </button>
        </div>
      </form>
    </dialog>
  );
}
