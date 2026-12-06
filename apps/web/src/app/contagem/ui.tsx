"use client";

import { useActionState, useMemo, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { closeCount, generateCount, resolveItems, type SampleFormState, saveSchedule, setScheduleActive } from "./actions";
import { differenceText, FREQUENCY_LABELS, quantityText, type Reason, reasonText, type Rules } from "./labels";

export interface Options {
  branches: { id: string; name: string; counters: { id: string; name: string }[] }[];
  categories: { id: string; level: number; name: string }[];
}

export interface ScheduleRow {
  id: string;
  branchId: string;
  branchName: string;
  name: string;
  assigneeId: string;
  assigneeName: string;
  frequency: string;
  nextRunOn: string | null;
  active: boolean;
  lastGeneratedAt: string | null;
  rules: Rules;
}

/** Hoje no horário de Brasília, no formato do campo de data. */
function today(): string {
  return new Date().toLocaleDateString("sv-SE", { timeZone: "America/Sao_Paulo" });
}

/** Agendamento novo ou a alteração de um que existe. */
export function ScheduleForm({ options, schedule }: { options: Options; schedule?: ScheduleRow }) {
  const [state, action, pending] = useActionState<SampleFormState, FormData>(saveSchedule, {});
  const [branchId, setBranchId] = useState(schedule?.branchId ?? (options.branches.length === 1 ? options.branches[0].id : ""));
  const [categories, setCategories] = useState<{ categoryId: string; quantity: string }[]>(
    schedule?.rules.subcategories.length
      ? schedule.rules.subcategories.map((rule) => ({ categoryId: rule.categoryId, quantity: String(rule.quantity) }))
      : [{ categoryId: "", quantity: "5" }],
  );
  const [noSale, setNoSale] = useState(Boolean(schedule?.rules.noSale));
  const counters = useMemo(() => options.branches.find((branch) => branch.id === branchId)?.counters ?? [], [options, branchId]);
  const rules = schedule?.rules;
  const setCategory = (index: number, change: Partial<{ categoryId: string; quantity: string }>) =>
    setCategories((list) => list.map((item, position) => (position === index ? { ...item, ...change } : item)));

  return (
    <form action={action} className={styles.stack}>
      {schedule && <input type="hidden" name="id" value={schedule.id} />}
      <div className={styles.inline}>
        <label>
          Nome
          <input name="name" required maxLength={80} size={28} defaultValue={schedule?.name ?? ""} placeholder="Contagem da semana" />
        </label>
        <label>
          Filial
          {schedule ? (
            <>
              <input type="hidden" name="branchId" value={schedule.branchId} />
              <input value={schedule.branchName} disabled />
            </>
          ) : (
            <select name="branchId" required value={branchId} onChange={(event) => setBranchId(event.target.value)}>
              <option value="" disabled>
                Escolha
              </option>
              {options.branches.map((branch) => (
                <option key={branch.id} value={branch.id}>
                  {branch.name}
                </option>
              ))}
            </select>
          )}
        </label>
        <label>
          Quem conta
          <select name="assigneeId" required defaultValue={schedule?.assigneeId ?? ""} key={branchId}>
            <option value="" disabled>
              {branchId ? "Escolha" : "Escolha a filial"}
            </option>
            {counters.map((person) => (
              <option key={person.id} value={person.id}>
                {person.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Repetição
          <select name="frequency" defaultValue={schedule?.frequency ?? "weekly"}>
            {Object.entries(FREQUENCY_LABELS).map(([value, label]) => (
              <option key={value} value={value}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          {schedule ? "Próxima contagem" : "Primeira contagem"}
          <input type="date" name="startOn" required min={today()} defaultValue={schedule?.nextRunOn && schedule.nextRunOn >= today() ? schedule.nextRunOn : today()} />
        </label>
      </div>
      {branchId && counters.length === 0 && (
        <p className={styles.warning}>
          Ninguém desta filial tem a permissão “Fazer a contagem por amostra no Suri Equipe”. Libere em Perfis.
        </p>
      )}

      <fieldset className={styles.fieldset}>
        <legend>Produtos por categoria ou subcategoria (sorteio entre os que têm saldo)</legend>
        {categories.map((item, index) => (
          <div className={styles.inline} key={index}>
            <label>
              Categoria
              <select name="categoryId" value={item.categoryId} onChange={(event) => setCategory(index, { categoryId: event.target.value })}>
                <option value="">Nenhuma</option>
                {options.categories.map((category) => (
                  <option key={category.id} value={category.id}>
                    {category.name}
                  </option>
                ))}
              </select>
            </label>
            <label>
              Quantidade de produtos
              <input
                type="number"
                name={`categoryQuantity${index}`}
                min={1}
                max={200}
                value={item.quantity}
                onChange={(event) => setCategory(index, { quantity: event.target.value })}
              />
            </label>
            {categories.length > 1 && (
              <button type="button" onClick={() => setCategories((list) => list.filter((_, position) => position !== index))}>
                Tirar
              </button>
            )}
          </div>
        ))}
        <div>
          <button type="button" onClick={() => setCategories((list) => [...list, { categoryId: "", quantity: "5" }])} disabled={categories.length >= 50}>
            Outra categoria
          </button>
        </div>
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>Produtos parados</legend>
        <div className={styles.inline}>
          <label className={styles.check}>
            <input type="checkbox" name="noSale" checked={noSale} onChange={(event) => setNoSale(event.target.checked)} />
            Com saldo e sem venda há
          </label>
          <label>
            Dias
            <input type="number" name="noSaleDays" min={1} max={730} defaultValue={rules?.noSale?.days ?? 60} disabled={!noSale} />
          </label>
          <label>
            Quantidade de produtos
            <input type="number" name="noSaleQuantity" min={1} max={500} defaultValue={rules?.noSale?.quantity ?? 10} disabled={!noSale} />
          </label>
        </div>
      </fieldset>

      <fieldset className={styles.fieldset}>
        <legend>O que aconteceu nos últimos dias</legend>
        <div className={styles.inline}>
          <label className={styles.check}>
            <input type="checkbox" name="canceledSales" defaultChecked={rules?.canceledSales ?? false} />
            Produtos das vendas canceladas
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="returns" defaultChecked={rules?.returns ?? false} />
            Produtos de todas as devoluções
          </label>
          <label className={styles.check}>
            <input type="checkbox" name="releasedInvoices" defaultChecked={rules?.releasedInvoices ?? false} />
            Produtos das notas de compra que precisaram do supervisor
          </label>
          <label>
            Olhar os últimos (dias)
            <input type="number" name="periodDays" min={1} max={90} defaultValue={rules?.periodDays ?? 7} />
          </label>
        </div>
        <p className={styles.hint}>
          Nota que precisou do supervisor: a conferência não bateu e a divergência foi aceita, ou o custo foi liberado com senha.
        </p>
      </fieldset>

      <div>
        <button type="submit" disabled={pending}>
          {schedule ? "Salvar agendamento" : "Agendar contagem"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.done && <p className={styles.success}>Agendamento salvo. A contagem aparece no Suri Equipe de quem conta no dia marcado.</p>}
    </form>
  );
}

/** Botões da linha do agendamento: gerar agora, pausar ou religar. */
export function ScheduleButtons({ schedule }: { schedule: ScheduleRow }) {
  const [generated, generate, generating] = useActionState<SampleFormState, FormData>(generateCount, {});
  const [toggled, toggle, toggling] = useActionState<SampleFormState, FormData>(setScheduleActive, {});
  return (
    <div className={styles.stack}>
      <div className={styles.actions}>
        <form action={generate}>
          <input type="hidden" name="id" value={schedule.id} />
          <button type="submit" disabled={generating}>
            Gerar agora
          </button>
        </form>
        {(schedule.active || schedule.frequency !== "once") && (
          <form action={toggle}>
            <input type="hidden" name="id" value={schedule.id} />
            <input type="hidden" name="active" value={String(!schedule.active)} />
            <button type="submit" disabled={toggling}>
              {schedule.active ? "Pausar" : "Religar"}
            </button>
          </form>
        )}
      </div>
      <ErrorNotice error={generated.error ?? toggled.error} />
    </div>
  );
}

export interface DetailItem {
  id: string;
  code: string | number;
  name: string;
  reasons: Reason[];
  systemQuantity: number | null;
  countedQuantity: number | null;
  difference: number | null;
  differenceValue: number | null;
  countedAt: string | null;
  byBatch: boolean;
  resolution: "adjusted" | "kept" | null;
  resolvedByName: string | null;
}

const money = (value: number) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

function resultText(item: DetailItem): string {
  if (item.countedQuantity === null) return "Ainda não contado";
  if (item.difference === 0) return "Bateu";
  if (item.resolution === "adjusted") return `Estoque ajustado por ${item.resolvedByName ?? "—"}`;
  if (item.resolution === "kept") return `Saldo mantido por ${item.resolvedByName ?? "—"}`;
  return item.byBatch ? "Diferença · ajuste por lote em Estoque" : "Diferença sem resposta";
}

/** A conferência: cada produto com o motivo de estar na amostra, o sistema, o contado e a diferença. */
export function ReviewTable({ id, items, closed, canAdjust }: { id: string; items: DetailItem[]; closed: boolean; canAdjust: boolean }) {
  const [state, action, pending] = useActionState<SampleFormState, FormData>(resolveItems, {});
  const open = items.filter((item) => item.countedQuantity !== null && item.difference !== 0 && item.resolution === null);
  const [checked, setChecked] = useState<Set<string>>(new Set());
  const selected = open.filter((item) => checked.has(item.id));
  const batchSelected = selected.some((item) => item.byBatch);
  const flip = (itemId: string) =>
    setChecked((current) => {
      const next = new Set(current);
      if (!next.delete(itemId)) next.add(itemId);
      return next;
    });
  const canResolve = !closed && open.length > 0;

  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={id} />
      <div className={styles.tableWrap}>
        <table>
          <thead>
            <tr>
              {canResolve && (
                <th>
                  <input
                    type="checkbox"
                    aria-label="Marcar todas as diferenças"
                    checked={selected.length === open.length}
                    onChange={(event) => setChecked(event.target.checked ? new Set(open.map((item) => item.id)) : new Set())}
                  />
                </th>
              )}
              <th>Produto</th>
              <th>Por que está na contagem</th>
              <th>Sistema</th>
              <th>Contado</th>
              <th>Diferença</th>
              <th>Valor</th>
              <th>Resultado</th>
            </tr>
          </thead>
          <tbody>
            {items.map((item) => {
              const pendingReview = open.includes(item);
              return (
                <tr key={item.id}>
                  {canResolve && (
                    <td>
                      {pendingReview && (
                        <input
                          type="checkbox"
                          name="itemId"
                          value={item.id}
                          aria-label={`Marcar ${item.name}`}
                          checked={checked.has(item.id)}
                          onChange={() => flip(item.id)}
                        />
                      )}
                    </td>
                  )}
                  <td>
                    {item.name}
                    <small className={styles.hint}> · {item.code}</small>
                  </td>
                  <td>
                    {item.reasons.map((reason, index) => (
                      <div key={index}>{reasonText(reason)}</div>
                    ))}
                  </td>
                  <td>{quantityText(item.systemQuantity)}</td>
                  <td>{quantityText(item.countedQuantity)}</td>
                  <td>{differenceText(item.difference)}</td>
                  <td>{item.difference ? money(item.differenceValue ?? 0) : "—"}</td>
                  <td>{resultText(item)}</td>
                </tr>
              );
            })}
          </tbody>
        </table>
      </div>
      {canResolve && (
        <fieldset className={styles.fieldset}>
          <legend>
            {selected.length === 0
              ? "Marque as diferenças para resolver"
              : `${selected.length} diferença(s) marcada(s)`}
          </legend>
          <div className={styles.inline}>
            {canAdjust && (
              <>
                <label>
                  Sua senha (para ajustar)
                  <input name="password" type="password" autoComplete="current-password" maxLength={200} />
                </label>
                <button type="submit" name="action" value="adjust" disabled={pending || selected.length === 0 || batchSelected}>
                  Ajustar o estoque para o contado
                </button>
              </>
            )}
            <button type="submit" name="action" value="keep" disabled={pending || selected.length === 0}>
              Manter o saldo do sistema
            </button>
          </div>
          <p className={styles.hint}>
            O ajuste lança no estoque a diferença vista na hora da contagem e fica registrado com o seu nome.
            {!canAdjust && " Você não tem a permissão de ajustar o estoque pela contagem: peça a quem tem, ou mantenha o saldo."}
            {batchSelected && " Produto controlado por lote é ajustado em Estoque, pelo lote; aqui só dá para manter o saldo."}
          </p>
        </fieldset>
      )}
      <ErrorNotice error={state.error} />
      {state.resolved !== undefined && <p className={styles.success}>{state.resolved} diferença(s) resolvida(s).</p>}
    </form>
  );
}

export function CloseForm({ id }: { id: string }) {
  const [state, action, pending] = useActionState<SampleFormState, FormData>(closeCount, {});
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={id} />
      <div>
        <button type="submit" disabled={pending}>
          Encerrar a conferência
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}
