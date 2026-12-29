"use client";

import Link from "next/link";
import { MouseEvent, useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { AddressFields } from "../address-fields";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import {
  addProductSupplier,
  changeProductSupplier,
  changeSupplier,
  createSupplier,
  LookupState,
  lookupCnpj,
  SupplierFormState,
} from "./actions";
import { documentLabel, documentText, fractionText } from "./format";
import type { PersonType } from "./problem";
import { formatDecimalOnBlur, QUANTITY } from "../shell/decimal-field";

export interface SupplierValues {
  cnpj?: string | null;
  legal_name?: string | null;
  trade_name?: string | null;
  state_registration?: string | null;
  phone?: string | null;
  email?: string | null;
  postal_code?: string | null;
  street?: string | null;
  street_number?: string | null;
  complement?: string | null;
  district?: string | null;
  city?: string | null;
  city_code?: string | null;
  state?: string | null;
  correction_by_email?: boolean;
}

export interface SupplierRow extends SupplierValues {
  id: string;
  cnpj: string;
  legal_name: string;
}

export interface SupplierOption {
  id: string;
  cnpj: string;
  legal_name: string;
}

export interface ProductSupplierRow {
  id: string;
  supplier_id: string;
  supplier_name: string;
  supplier_cnpj: string;
  supplier_code: string;
  /** Nome do produto no fornecedor (o da nota de compra mais recente). */
  supplier_description: string | null;
  fraction_quantity: string | null;
  effective_fraction: string;
}

const confirmFirst = (message: string) => (event: MouseEvent<HTMLButtonElement>) => {
  if (!window.confirm(message)) event.preventDefault();
};

/** Conta os envios que deram certo. Na key, devolve o formulário vazio; num erro, o que foi digitado continua. */
function useGeneration(state: SupplierFormState) {
  const [generation, setGeneration] = useState(0);
  const [seen, setSeen] = useState(state);
  if (state !== seen) {
    setSeen(state);
    if (state.done) setGeneration(generation + 1);
  }
  return generation;
}

function Field({
  label,
  name,
  initial,
  ...rest
}: { label: string; name: string; initial?: string | null } & React.InputHTMLAttributes<HTMLInputElement>) {
  return (
    <label>
      {label}
      <input name={name} defaultValue={initial ?? ""} {...rest} />
    </label>
  );
}

/**
 * Destaca o campo recusado, põe o cursor nele e mostra o aviso ao lado: a mensagem completa fica no
 * fim do formulário, que pode estar fora da vista. Mexer em qualquer campo tira o aviso.
 */
function useRefusedField(state: SupplierFormState) {
  const ref = useRef<HTMLFormElement>(null);
  useEffect(() => {
    const form = ref.current;
    const input = state.field ? form?.elements.namedItem(state.field) : null;
    if (!form || !(input instanceof HTMLInputElement || input instanceof HTMLSelectElement)) return;
    const clear = () => {
      input.removeAttribute("aria-invalid");
      input.setCustomValidity("");
    };
    input.setAttribute("aria-invalid", "true");
    input.setCustomValidity(state.error ? `${state.error.message} ${state.error.action}` : "");
    input.reportValidity();
    form.addEventListener("input", clear, { once: true });
    return () => {
      clear();
      form.removeEventListener("input", clear);
    };
  }, [state]);
  return ref;
}

/** Pessoa física não tem razão social nem, em geral, inscrição estadual (só aparece se já estiver gravada). */
function SupplierFields({ values, personType, disabled }: { values: SupplierValues; personType: PersonType; disabled?: boolean }) {
  const individual = personType === "individual";
  const registration = !individual || Boolean(values.state_registration);
  return (
    <>
      <div className={styles.inline}>
        <Field label={individual ? "Nome completo" : "Razão social"} name="legalName" initial={values.legal_name} required maxLength={150} size={30} disabled={disabled} />
        <Field label={individual ? "Como é conhecido (opcional)" : "Nome fantasia"} name="tradeName" initial={values.trade_name} maxLength={150} size={30} disabled={disabled} />
        {registration && (
          <Field label="Inscrição estadual" name="stateRegistration" initial={values.state_registration} maxLength={20} placeholder="Número ou ISENTO" disabled={disabled} />
        )}
      </div>
      <div className={styles.inline}>
        <Field label="Telefone" name="phone" initial={values.phone} maxLength={20} disabled={disabled} />
        <Field label="E-mail" name="email" type="email" initial={values.email} maxLength={200} size={30} disabled={disabled} />
      </div>
      <AddressFields values={values} disabled={disabled} />
      {registration && (
        <p className={styles.hint}>
          Na inscrição estadual vai o número, não a sigla do estado. Sem inscrição, deixe vazio ou escreva ISENTO.
        </p>
      )}
      {values.correction_by_email !== undefined && (
        <label className={styles.check}>
          <input type="checkbox" name="correctionByEmail" defaultChecked={values.correction_by_email} disabled={disabled} />
          Carta de correção automática por e-mail: quando a entrada corrigir lote ou MS de uma nota deste fornecedor, a central
          manda o pedido da carta para o e-mail dele.
        </label>
      )}
    </>
  );
}

export function CreateSupplierForm() {
  const [lookup, lookupAction, looking] = useActionState<LookupState, FormData>(lookupCnpj, {});
  const [state, action, pending] = useActionState<SupplierFormState, FormData>(createSupplier, {});
  const [personType, setPersonType] = useState<PersonType | null>(null);
  const form = useRefusedField(state);
  const individual = personType === "individual";
  // O que veio da consulta é da empresa: não passa para o cadastro da pessoa física.
  const found = personType === "company" && !lookup.individual ? lookup : {};
  const data = found.data;

  const choice = (
    <fieldset className={styles.fieldset}>
      <legend>Tipo do fornecedor</legend>
      <div className={styles.inline}>
        <label className={styles.check}>
          <input type="radio" name="supplierKind" checked={personType === "company"} onChange={() => setPersonType("company")} />
          Pessoa jurídica (CNPJ)
        </label>
        <label className={styles.check}>
          <input type="radio" name="supplierKind" checked={individual} onChange={() => setPersonType("individual")} />
          Pessoa física (CPF)
        </label>
      </div>
    </fieldset>
  );
  if (!personType) {
    return (
      <div className={styles.stack}>
        {choice}
        <p className={styles.hint}>Escolha o tipo para aparecerem os dados do cadastro.</p>
      </div>
    );
  }

  return (
    <div className={styles.stack}>
      {choice}
      {!individual && (
        <form action={lookupAction} onSubmit={keepValues(lookupAction)} className={styles.device}>
          <div className={styles.inline}>
            <label>
              CNPJ para consultar
              <input name="document" required maxLength={20} defaultValue={lookup.document ?? ""} />
            </label>
            <button type="submit" disabled={looking}>
              {looking ? "Consultando..." : "Consultar CNPJ"}
            </button>
          </div>
          <p className={styles.hint}>Preenche os dados pelos serviços públicos da Receita. Confira antes de salvar.</p>
          {lookup.individual && (
            <p className={styles.warning} role="alert">
              Este número é um CPF. Para cadastrar com ele, escolha Pessoa física acima.
            </p>
          )}
          <ErrorNotice error={lookup.error} />
        </form>
      )}
      {data && !data.active && (
        <p className={styles.warning} role="alert">
          Atenção: este CNPJ está com a situação {data.statusText ?? "irregular"} na Receita.
        </p>
      )}
      <form
        ref={form}
        key={`${found.document ?? ""}-${data?.legalName ?? ""}`}
        action={action}
        onSubmit={keepValues(action)}
        className={styles.stack}
      >
        <input type="hidden" name="personType" value={personType} />
        <div className={styles.inline}>
          {/* Trocar o tipo esvazia só o documento: o resto do que foi digitado continua. */}
          <Field
            key={personType}
            label={individual ? "CPF" : "CNPJ"}
            name="cnpj"
            initial={found.document}
            required
            maxLength={20}
            inputMode={individual ? "numeric" : undefined}
            placeholder={individual ? "000.000.000-00" : "00.000.000/0000-00"}
          />
        </div>
        <SupplierFields
          personType={personType}
          values={{
            legal_name: data?.legalName,
            trade_name: data?.tradeName,
            phone: data?.phone,
            postal_code: data?.postalCode,
            street: data?.street,
            street_number: data?.streetNumber,
            complement: data?.complement,
            district: data?.district,
            city: data?.city,
            city_code: data?.cityCode,
            state: data?.state,
          }}
        />
        <p className={styles.hint}>
          {individual
            ? "O CPF não muda depois do cadastro, porque os títulos do fornecedor ficam ligados a ele. Serve para despesas e títulos: a entrada de nota só aceita fornecedor com CNPJ."
            : "O CNPJ não muda depois do cadastro, porque as notas e os títulos do fornecedor ficam ligados a ele."}
        </p>
        <div>
          <button type="submit" disabled={pending}>
            Cadastrar fornecedor
          </button>
        </div>
        <ErrorNotice error={state.error} />
      </form>
    </div>
  );
}

export function SupplierForm({ supplier, canManage }: { supplier: SupplierRow; canManage: boolean }) {
  const [state, action, pending] = useActionState<SupplierFormState, FormData>(changeSupplier, {});
  const form = useRefusedField(state);
  return (
    <form ref={form} action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="id" value={supplier.id} />
      <p className={styles.hint}>{documentLabel(supplier.cnpj)} {documentText(supplier.cnpj)}</p>
      <SupplierFields values={supplier} personType={supplier.cnpj.length === 11 ? "individual" : "company"} disabled={!canManage} />
      {canManage && (
        <div className={styles.inline}>
          <button type="submit" name="intent" value="save" disabled={pending}>
            Salvar fornecedor
          </button>
          <button
            type="submit"
            name="intent"
            value="delete"
            className={styles.danger}
            disabled={pending}
            onClick={confirmFirst(`Encerrar o fornecedor ${supplier.legal_name}? Os códigos dele nos produtos também serão encerrados.`)}
          >
            Encerrar fornecedor
          </button>
        </div>
      )}
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Fornecedor salvo.
        </p>
      )}
    </form>
  );
}

/** Um código do fornecedor no produto: ajusta o fracionamento ou remove. */
export function ProductSupplierForm({
  row,
  canManage,
  next,
  title,
}: {
  row: { id: string; supplier_code: string; supplier_description: string | null; fraction_quantity: string | null; effective_fraction: string };
  canManage: boolean;
  next: string;
  title: React.ReactNode;
}) {
  const [state, action, pending] = useActionState<SupplierFormState, FormData>(changeProductSupplier, {});
  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.device}>
      <input type="hidden" name="id" value={row.id} />
      <input type="hidden" name="next" value={next} />
      <div className={styles.inline}>
        {title}
        <span>
          Código <strong>{row.supplier_code}</strong>
        </span>
        <span>
          Nome no fornecedor{" "}
          {row.supplier_description ? <strong>{row.supplier_description}</strong> : <span className={styles.hint}>ainda sem nota de compra</span>}
        </span>
        <span className={styles.hint}>Fracionamento em uso: {fractionText(row.effective_fraction)}</span>
      </div>
      <div className={styles.inline}>
        <label>
          Fracionamento próprio
          <input
            name="fractionQuantity"
            inputMode="decimal"
            onBlur={formatDecimalOnBlur(QUANTITY)}
            size={8}
            placeholder="Do código de barras"
            defaultValue={fractionText(row.fraction_quantity)}
            disabled={!canManage}
          />
        </label>
        {canManage && (
          <>
            <button type="submit" name="intent" value="save" disabled={pending}>
              Salvar
            </button>
            <button
              type="submit"
              name="intent"
              value="remove"
              className={styles.danger}
              disabled={pending}
              onClick={confirmFirst(`Remover o código ${row.supplier_code}?`)}
            >
              Remover
            </button>
          </>
        )}
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function AddProductSupplierForm({ productId, suppliers }: { productId: string; suppliers: SupplierOption[] }) {
  const [state, action, pending] = useActionState<SupplierFormState, FormData>(addProductSupplier, {});
  const generation = useGeneration(state);
  if (suppliers.length === 0) {
    return (
      <p className={styles.hint}>
        Nenhum fornecedor cadastrado. <Link href="/fornecedores/novo">Cadastrar fornecedor</Link>.
      </p>
    );
  }
  return (
    <form key={generation} action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="productId" value={productId} />
      <div className={styles.inline}>
        <label>
          Fornecedor
          <select name="supplierId" required defaultValue="">
            <option value="">Selecione</option>
            {suppliers.map((supplier) => (
              <option key={supplier.id} value={supplier.id}>
                {supplier.legal_name} · {documentText(supplier.cnpj)}
              </option>
            ))}
          </select>
        </label>
        <label>
          Código do fornecedor
          <input name="supplierCode" required maxLength={60} size={16} />
        </label>
        <label>
          Fracionamento próprio
          <input name="fractionQuantity" inputMode="decimal" onBlur={formatDecimalOnBlur(QUANTITY)} size={8} placeholder="Do código de barras" />
        </label>
        <button type="submit" disabled={pending}>
          Ligar código
        </button>
      </div>
      <p className={styles.hint}>
        Use o código como vem na nota do fornecedor. O fracionamento próprio vale só para as compras com este código.
      </p>
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Código ligado ao produto.
        </p>
      )}
    </form>
  );
}
