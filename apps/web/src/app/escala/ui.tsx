"use client";

import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { saveScheduleSetting, saveScheduleShift, type ScheduleState, setSchedulePerson } from "./actions";
import { type DayHours, type Floor, PERIODS, type Period, type ScheduleConfig, type SchedulePerson, type ScheduleRole, type Shift, WEEK_ORDER, WEEKDAYS } from "./format";
import { formatDecimalOnBlur, PLAIN } from "../shell/decimal-field";

type DraftFloor = Floor & { key: number };

/** "14:00" menos 5 minutos → "13:55": o horário de quem rende, com a sobre-escala. */
function earlier(time: string, minutes: number): string {
  const total = Math.max(0, Number(time.slice(0, 2)) * 60 + Number(time.slice(3, 5)) - minutes);
  return `${String(Math.floor(total / 60)).padStart(2, "0")}:${String(total % 60).padStart(2, "0")}`;
}

/** Regras da filial: horário de cada dia, piso por perfil, sobre-escala e domingos de folga. */
export function SettingForm({ config }: { config: ScheduleConfig }) {
  const [state, action, pending] = useActionState<ScheduleState, FormData>(saveScheduleSetting, {});
  const [week, setWeek] = useState<DayHours[]>(config.setting.week_hours);
  const [floors, setFloors] = useState<DraftFloor[]>(config.setting.floors.map((floor, index) => ({ ...floor, key: index })));
  const [nextKey, setNextKey] = useState(config.setting.floors.length);
  const [capacity, setCapacity] = useState<Record<string, string>>(() =>
    Object.fromEntries(config.setting.coupon_capacity.map((item) => [item.roleId, String(item.perHour)])),
  );
  const [overlap, setOverlap] = useState(String(config.setting.overlap_minutes));
  const [sundays, setSundays] = useState(String(config.setting.min_sundays_off));
  const [tolerance, setTolerance] = useState(String(config.setting.hours_tolerance_minutes));

  const day = (weekday: number) => week.find((item) => item.weekday === weekday) as DayHours;
  const patchDay = (weekday: number, patch: Partial<DayHours>) => setWeek((list) => list.map((item) => (item.weekday === weekday ? { ...item, ...patch } : item)));
  const patchFloor = (key: number, patch: Partial<Floor>) => setFloors((list) => list.map((item) => (item.key === key ? { ...item, ...patch } : item)));
  const copyMonday = () => {
    const monday = day(1);
    setWeek((list) => list.map((item) => (item.weekday >= 2 && item.weekday <= 5 ? { ...item, closed: monday.closed, open: monday.open, close: monday.close } : item)));
  };
  const addFloor = () => {
    const open = week.find((item) => !item.closed);
    setFloors((list) => [...list, { key: nextKey, roleId: config.roles[0]?.id ?? "", from: open?.open ?? "08:00", to: open?.close ?? "22:00", people: 1 }]);
    setNextKey(nextKey + 1);
  };
  const data = {
    weekHours: week.map((item) => ({ weekday: item.weekday, closed: item.closed, open: item.closed ? null : item.open, close: item.closed ? null : item.close })),
    floors: floors.map((floor) => ({ roleId: floor.roleId, from: floor.from, to: floor.to, people: Number(floor.people) })),
    couponCapacity: Object.entries(capacity)
      .filter(([, value]) => value.trim() !== "")
      .map(([roleId, value]) => ({ roleId, perHour: Number(value) })),
    overlapMinutes: Number(overlap),
    minSundaysOff: Number(sundays),
    hoursToleranceMinutes: Number(tolerance),
  };

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branch" value={config.branch.id} />
      <input type="hidden" name="data" value={JSON.stringify(data)} />
      <fieldset className={styles.fieldset}>
        <legend>Horário da loja</legend>
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Dia</th>
                <th>Abre</th>
                <th>Fecha</th>
                <th>Fechada</th>
              </tr>
            </thead>
            <tbody>
              {WEEK_ORDER.map((weekday) => {
                const item = day(weekday);
                return (
                  <tr key={weekday}>
                    <td>{WEEKDAYS[weekday]}</td>
                    <td>
                      <input
                        type="time"
                        aria-label={`${WEEKDAYS[weekday]}: abre`}
                        required={!item.closed}
                        disabled={item.closed}
                        value={item.open ?? ""}
                        onChange={(event) => patchDay(weekday, { open: event.target.value })}
                      />
                    </td>
                    <td>
                      <input
                        type="time"
                        aria-label={`${WEEKDAYS[weekday]}: fecha`}
                        required={!item.closed}
                        disabled={item.closed}
                        value={item.close ?? ""}
                        onChange={(event) => patchDay(weekday, { close: event.target.value })}
                      />
                    </td>
                    <td>
                      <input
                        type="checkbox"
                        aria-label={`${WEEKDAYS[weekday]}: fechada`}
                        checked={item.closed}
                        onChange={(event) =>
                          patchDay(weekday, event.target.checked ? { closed: true } : { closed: false, open: item.open ?? "08:00", close: item.close ?? "22:00" })
                        }
                      />
                    </td>
                  </tr>
                );
              })}
            </tbody>
          </table>
        </div>
        <button type="button" onClick={copyMonday}>
          Copiar a segunda para terça a sexta
        </button>
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>Piso por perfil</legend>
        <p className={styles.hint}>
          O mínimo de pessoas de cada perfil na loja, por faixa de horário. A escala avisa quando alguma faixa fica abaixo disso.
        </p>
        {floors.length === 0 && <p className={styles.hint}>Nenhum piso cadastrado: a escala não avisa falta de gente.</p>}
        {floors.map((floor) => (
          <div key={floor.key} className={styles.inline}>
            <label>
              Perfil
              <select value={floor.roleId} onChange={(event) => patchFloor(floor.key, { roleId: event.target.value })}>
                {config.roles.map((role) => (
                  <option key={role.id} value={role.id}>
                    {role.name} ({role.people} na filial)
                  </option>
                ))}
              </select>
            </label>
            <label>
              Das
              <input type="time" required value={floor.from} onChange={(event) => patchFloor(floor.key, { from: event.target.value })} />
            </label>
            <label>
              Até
              <input type="time" required value={floor.to} onChange={(event) => patchFloor(floor.key, { to: event.target.value })} />
            </label>
            <label>
              Pessoas
              <input
                type="number"
                required
                min={1}
                max={50}
                style={{ width: "5rem" }}
                value={floor.people}
                onChange={(event) => patchFloor(floor.key, { people: Number(event.target.value) })}
              />
            </label>
            <button type="button" className={styles.danger} onClick={() => setFloors((list) => list.filter((item) => item.key !== floor.key))}>
              Tirar
            </button>
          </div>
        ))}
        <button type="button" onClick={addFloor} disabled={config.roles.length === 0}>
          Adicionar faixa
        </button>
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>Capacidade de atendimento</legend>
        <p className={styles.hint}>
          Quantos cupons por hora uma pessoa de cada perfil atende. Com isso, a grade usa a meta de cupons do mês (lançada em Metas) para dizer
          quantas pessoas cada hora precisa, e cobra o maior entre isso e o piso. Deixe em branco o perfil que fica só com o piso, como o
          farmacêutico.
        </p>
        <div className={styles.inline}>
          {config.roles.map((role) => (
            <label key={role.id}>
              {role.name}
              <input
                type="number"
                min={1}
                max={500}
                style={{ width: "6rem" }}
                placeholder="só piso"
                aria-label={`Cupons por hora por pessoa: ${role.name}`}
                value={capacity[role.id] ?? ""}
                onChange={(event) => setCapacity((current) => ({ ...current, [role.id]: event.target.value }))}
              />
            </label>
          ))}
        </div>
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>Regras</legend>
        <div className={styles.inline}>
          <label>
            Sobre-escala (minutos)
            <input type="number" required min={0} max={60} style={{ width: "6rem" }} value={overlap} onChange={(event) => setOverlap(event.target.value)} />
          </label>
          <label>
            Domingos de folga no mês (mínimo)
            <input type="number" required min={0} max={5} style={{ width: "6rem" }} value={sundays} onChange={(event) => setSundays(event.target.value)} />
          </label>
          <label>
            Tolerância das horas da semana (minutos)
            <input type="number" required min={0} max={600} style={{ width: "6rem" }} value={tolerance} onChange={(event) => setTolerance(event.target.value)} />
          </label>
        </div>
        <p className={styles.hint}>
          Sobre-escala: quem rende precisa chegar esse tempo antes de o outro sair. Com {Number(overlap) || 0} min, quem rende às 14:00 começa às{" "}
          {earlier("14:00", Number(overlap) || 0)}. A tolerância é quanto as horas da pessoa na semana podem diferir da carga dela sem virar aviso.
        </p>
      </fieldset>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          Gravar as regras
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.done && <p role="status">{state.done}</p>}
    </form>
  );
}

/** Cria ou altera um turno. O perfil não muda depois de criado. */
export function ShiftForm({ branchId, roles, overlap, shift }: { branchId: string; roles: ScheduleRole[]; overlap: number; shift?: Shift }) {
  const [state, action, pending] = useActionState<ScheduleState, FormData>(saveScheduleShift, {});
  const [roleId, setRoleId] = useState(shift?.role_id ?? roles[0]?.id ?? "");
  const [name, setName] = useState(shift?.name ?? "");
  const [period, setPeriod] = useState<Period>(shift?.period ?? "morning");
  const [start, setStart] = useState(shift?.start_time ?? "");
  const [end, setEnd] = useState(shift?.end_time ?? "");
  const [rest, setRest] = useState(String(shift?.break_minutes ?? 0));
  const [restAt, setRestAt] = useState(shift?.break_start ?? "");
  const [active, setActive] = useState(shift?.is_active ?? true);
  const withRest = Number(rest) > 0;
  const data = {
    roleId, name: name.trim(), period, startTime: start, endTime: end, breakMinutes: Number(rest), breakStart: withRest ? restAt : null, isActive: active,
  };

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="branch" value={branchId} />
      {shift && <input type="hidden" name="id" value={shift.id} />}
      <input type="hidden" name="data" value={JSON.stringify(data)} />
      <div className={styles.inline}>
        <label>
          Perfil
          <select value={roleId} disabled={Boolean(shift)} onChange={(event) => setRoleId(event.target.value)}>
            {roles.map((role) => (
              <option key={role.id} value={role.id}>
                {role.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Nome do turno
          <input required maxLength={40} size={18} placeholder="Manhã" value={name} onChange={(event) => setName(event.target.value)} />
        </label>
        <label>
          Período
          <select value={period} onChange={(event) => setPeriod(event.target.value as Period)}>
            {PERIODS.map((item) => (
              <option key={item.code} value={item.code}>
                {item.label}
              </option>
            ))}
          </select>
        </label>
      </div>
      <div className={styles.inline}>
        <label>
          Começa
          <input type="time" required value={start} onChange={(event) => setStart(event.target.value)} />
        </label>
        <label>
          Termina
          <input type="time" required value={end} onChange={(event) => setEnd(event.target.value)} />
        </label>
        <label>
          Intervalo (minutos)
          <input type="number" required min={0} max={180} style={{ width: "6rem" }} value={rest} onChange={(event) => setRest(event.target.value)} />
        </label>
        {withRest && (
          <label>
            Intervalo sugerido às
            <input type="time" required value={restAt} onChange={(event) => setRestAt(event.target.value)} />
          </label>
        )}
      </div>
      <p className={styles.hint}>
        O período é o que se compara com o turno preferido de cada pessoa. O intervalo (almoço ou descanso) não conta como hora trabalhada; o
        horário é uma sugestão, e o gerente ajusta o de cada pessoa ao montar a escala.
        {overlap > 0 && ` Para render um colega às 14:00 com a sobre-escala de ${overlap} min, comece o turno às ${earlier("14:00", overlap)}.`}
      </p>
      {shift && (
        <label className={styles.check}>
          <input type="checkbox" checked={active} onChange={(event) => setActive(event.target.checked)} />
          Turno em uso (desmarque para não oferecer mais na escala)
        </label>
      )}
      <div className={styles.inline}>
        <button type="submit" disabled={pending || roleId === ""}>
          {shift ? "Gravar o turno" : "Criar turno"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.done && <p role="status">{state.done}</p>}
    </form>
  );
}

/** Carga semanal e turno preferido de uma pessoa, na linha dela. */
export function PersonForm({ branchId, person }: { branchId: string; person: SchedulePerson }) {
  const [state, action, pending] = useActionState<ScheduleState, FormData>(setSchedulePerson, {});
  const hours = person.weekly_minutes === null ? "" : String(person.weekly_minutes / 60).replace(".", ",");
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="branch" value={branchId} />
      <input type="hidden" name="userId" value={person.user_id} />
      <label>
        Carga semanal (horas)
        <input name="weeklyHours" inputMode="decimal" onBlur={formatDecimalOnBlur(PLAIN)} size={5} placeholder="44" defaultValue={hours} aria-label={`Carga semanal de ${person.name}, em horas`} />
      </label>
      <label>
        Turno preferido
        <select name="preferredPeriod" defaultValue={person.preferred_period ?? ""} aria-label={`Turno preferido de ${person.name}`}>
          <option value="">Sem preferência</option>
          {PERIODS.map((item) => (
            <option key={item.code} value={item.code}>
              {item.label}
            </option>
          ))}
        </select>
      </label>
      <button type="submit" disabled={pending}>
        Salvar
      </button>
      <ErrorNotice error={state.error} />
      {state.done && <span role="status">{state.done}</span>}
    </form>
  );
}
