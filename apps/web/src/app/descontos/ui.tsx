"use client";

import { useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { LEVELS } from "../regras/format";
import type { CategoryOption, GroupOption, NamedOption } from "../regras/ui";
import {
  DiscountFormState,
  saveCustomerGroup,
  setCustomerGroup,
  simulateDiscounts,
  SimulationState,
} from "./actions";
import { PAYMENT_METHODS } from "./format";
import { DiscountTable, discountLevelLabel } from "./discount-table";
import styles from "../terminais/page.module.css";
import { formatDecimalOnBlur, MONEY, QUANTITY } from "../shell/decimal-field";

const CATEGORY_LEVEL: Record<string, number> = { department: 1, category: 2, subcategory: 3 };
const GROUP_KIND: Record<string, string> = {
  price_family: "price_family",
  pricing_group: "pricing",
  commission_group: "commission",
};

function categoryLabel(category: CategoryOption, categories: CategoryOption[]): string {
  const parent = categories.find((item) => item.id === category.parent_id);
  return parent ? `${categoryLabel(parent, categories)} > ${category.name}` : category.name;
}

const brl = (cents: number) => (cents / 100).toLocaleString("pt-BR", { style: "currency", currency: "BRL" });

export function CreateDiscountForm({
  manufacturers,
  categories,
  groups,
  branches,
  customerGroups,
  agreements,
}: {
  manufacturers: NamedOption[];
  categories: CategoryOption[];
  groups: GroupOption[];
  branches: NamedOption[];
  customerGroups: NamedOption[];
  agreements: NamedOption[];
}) {
  const [name, setName] = useState("");
  const [level, setLevel] = useState("product");
  const categoryLevel = CATEGORY_LEVEL[level];
  const groupKind = GROUP_KIND[level];
  // O que pode ser incluído na tabela no "Vale para" escolhido (o produto entra pelo código de barras).
  const targets: NamedOption[] =
    level === "manufacturer"
      ? manufacturers
      : categoryLevel
        ? categories.filter((item) => item.level === categoryLevel).map((item) => ({ id: item.id, name: categoryLabel(item, categories) }))
        : groupKind
          ? groups.filter((item) => item.kind === groupKind)
          : [];

  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Nome (aparece no caixa)
          <input required maxLength={80} size={Math.max(28, name.length + 2)} value={name} onChange={(event) => setName(event.target.value)} />
        </label>
        <label>
          Vale para
          <select value={level} onChange={(event) => setLevel(event.target.value)}>
            {LEVELS.map((item) => (
              <option key={item.code} value={item.code}>
                {discountLevelLabel(item.code)}
              </option>
            ))}
          </select>
        </label>
      </div>
      <DiscountTable
        name={name}
        level={level}
        targets={targets}
        branches={branches}
        customerGroups={customerGroups}
        agreements={agreements}
        onCreated={() => setName("")}
      />
    </div>
  );
}

export function SimulatorForm({ branches, agreements }: { branches: NamedOption[]; agreements: NamedOption[] }) {
  const [state, action, pending] = useActionState<SimulationState, FormData>(simulateDiscounts, {});
  return (
    <form action={action} className={styles.stack}>
      {[1, 2, 3].map((n) => (
        <div key={n} className={styles.inline}>
          <label>
            Produto {n} (código ou código de barras)
            <input name={`product${n}`} maxLength={30} required={n === 1} />
          </label>
          <label>
            Quantidade
            <input name={`quantity${n}`} inputMode="decimal" onBlur={formatDecimalOnBlur(QUANTITY)} size={5} defaultValue="1" />
          </label>
          <label>
            Preço (R$)
            <input name={`price${n}`} inputMode="decimal" onBlur={formatDecimalOnBlur(MONEY)} size={7} />
          </label>
        </div>
      ))}
      <div className={styles.inline}>
        <label>
          Filial
          <select name="branchId" required defaultValue={branches[0]?.id ?? ""}>
            {branches.map((branch) => (
              <option key={branch.id} value={branch.id}>
                {branch.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Pagamento
          <select name="paymentMethod" defaultValue="">
            <option value="">Ainda não escolhido</option>
            {Object.entries(PAYMENT_METHODS).map(([code, label]) => (
              <option key={code} value={code}>
                {label}
              </option>
            ))}
          </select>
        </label>
        <label>
          Convênio
          <select name="agreementId" defaultValue="">
            <option value="">Nenhum</option>
            {agreements.map((item) => (
              <option key={item.id} value={item.id}>
                {item.name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Cupom
          <input name="coupon" maxLength={20} size={10} />
        </label>
        <button type="submit" disabled={pending}>
          Simular
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.lines && (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Produto</th>
                <th>Valor</th>
                <th>Desconto</th>
                <th>Por quê</th>
              </tr>
            </thead>
            <tbody>
              {state.lines.map((line) => (
                <tr key={line.line}>
                  <td>{line.name}</td>
                  <td>{brl(Math.round(line.quantity * line.unit_price * 100))}</td>
                  <td>{brl(Number(line.total_cents))}</td>
                  <td>
                    {line.applied.length === 0
                      ? "Nenhum desconto automático."
                      : line.applied.map((item) => (
                          <small key={item.rule_id}>
                            {item.name}: {brl(Number(item.amount_cents))}
                          </small>
                        ))}
                  </td>
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </form>
  );
}

export function CustomerGroupForm({ group }: { group?: NamedOption }) {
  const [state, action, pending] = useActionState<DiscountFormState, FormData>(saveCustomerGroup, {});
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done && !group) form.current?.reset();
  }, [state, group]);
  return (
    <form ref={form} action={action} className={styles.inline}>
      {group && <input type="hidden" name="id" value={group.id} />}
      <label>
        {group ? "Nome" : "Novo grupo"}
        <input name="name" required maxLength={60} defaultValue={group?.name ?? ""} />
      </label>
      <button type="submit" name="intent" value="save" disabled={pending}>
        {group ? "Renomear" : "Criar grupo"}
      </button>
      {group && (
        <button type="submit" name="intent" value="remove" className={styles.danger} disabled={pending} formNoValidate>
          Tirar
        </button>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Grupo do cliente, na ficha dele (para o desconto por grupo). */
export function CustomerGroupSelect({
  customerId,
  current,
  groups,
  canManage,
}: {
  customerId: string;
  current: string | null;
  groups: NamedOption[];
  canManage: boolean;
}) {
  const [state, action, pending] = useActionState<DiscountFormState, FormData>(setCustomerGroup, {});
  return (
    <form action={action} className={styles.inline}>
      <input type="hidden" name="customerId" value={customerId} />
      <label>
        Grupo
        <select name="groupId" defaultValue={current ?? ""} disabled={!canManage}>
          <option value="">Sem grupo</option>
          {groups.map((group) => (
            <option key={group.id} value={group.id}>
              {group.name}
            </option>
          ))}
        </select>
      </label>
      {canManage && (
        <button type="submit" disabled={pending}>
          Salvar grupo
        </button>
      )}
      <ErrorNotice error={state.error} />
      {state.done && <p role="status">Grupo salvo.</p>}
    </form>
  );
}
