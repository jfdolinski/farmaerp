"use client";

import {
  useActionState,
  useEffect,
  useRef,
  useState,
} from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import { PRODUCT_KINDS, type ProductKind } from "./kinds";
import {
  addBarcode,
  changeBarcode,
  changeEntry,
  createEntry,
  createProduct,
  ProductFormState,
  saveCategoryPriceRange,
  updateProduct,
} from "./actions";
import styles from "../terminais/page.module.css";
import fields from "./product-fields.module.css";
import { formatDecimalOnBlur, QUANTITY, SIGNED_MONEY } from "../shell/decimal-field";

export interface CategoryRow {
  id: string;
  parent_id: string | null;
  level: number;
  name: string;
  /** Intervalo de alteração de preço, em reais; vazio usa o do nível de cima. */
  price_change_min?: number | null;
  price_change_max?: number | null;
}

export interface GroupRow {
  id: string;
  kind: "commission" | "pricing" | "price_family" | "purchase";
  name: string;
}

/** Quem pode ser responsável por um grupo de compra. */
export interface PersonOption {
  id: string;
  name: string;
}

/** O responsável de um grupo de compra; inativo quando o usuário foi desativado depois. */
export interface GroupResponsible {
  groupId: string;
  userId: string;
  name: string;
  active: boolean;
}

export interface ChannelRow {
  id: string;
  name: string;
}

export interface ProductStructure {
  categories: CategoryRow[];
  groups: GroupRow[];
  channels: ChannelRow[];
  units: UnitRow[];
  responsibles: GroupResponsible[];
  people: PersonOption[];
}

/** Unidade de medida da lista fixa do banco. */
export interface UnitRow {
  code: string;
  name: string;
  fractional: boolean;
}

/** Item do Catálogo mostrado junto do nome do produto. */
export interface CatalogIdentity {
  name: string | null;
  manufacturer: string | null;
  brand?: string | null;
}

export interface ProductValues {
  id?: string;
  catalog_product_id?: string | null;
  display_name?: string;
  own_manufacturer?: string | null;
  category_id?: string | null;
  commission_group_id?: string | null;
  pricing_group_id?: string | null;
  price_family_id?: string | null;
  purchase_group_id?: string | null;
  uses_pmc?: boolean;
  online_sale_blocked?: boolean;
  fraction_quantity?: string | number;
  unit?: string;
  sold_by_weight?: boolean;
  kind?: ProductKind;
  /** O tipo trava na primeira movimentação (entrada, estoque ou venda). */
  kind_locked?: boolean;
}

function KindSelect({ value, locked, disabled }: { value?: ProductKind; locked?: boolean; disabled?: boolean }) {
  const [kind, setKind] = useState<ProductKind>(value ?? "resale");
  const hint = PRODUCT_KINDS.find((k) => k.value === kind)?.hint;
  return (
    <div className={styles.inline}>
      <label>
        Tipo
        <select
          name="kind"
          value={kind}
          onChange={(event) => setKind(event.target.value as ProductKind)}
          disabled={disabled || locked}
        >
          {PRODUCT_KINDS.map((option) => (
            <option key={option.value} value={option.value}>
              {option.label}
            </option>
          ))}
        </select>
      </label>
      <p className={styles.hint}>
        {hint}
        {locked && " O tipo não muda mais: o produto já teve entrada, estoque ou venda."}
      </p>
    </div>
  );
}

/** Unidade e "Vendido por peso", que só existe no quilograma. */
function UnitFields({ units, unit, byWeight, disabled }: { units: UnitRow[]; unit?: string; byWeight?: boolean; disabled?: boolean }) {
  const [current, setCurrent] = useState(unit ?? "UN");
  const [weight, setWeight] = useState(byWeight ?? false);
  const kilogram = current === "KG";
  return (
    <>
      <label>
        Unidade
        <select name="unit" value={current} onChange={(event) => setCurrent(event.target.value)} disabled={disabled}>
          {units.map((option) => (
            <option key={option.code} value={option.code}>
              {option.code} · {option.name}
            </option>
          ))}
        </select>
      </label>
      <label
        className={styles.check}
        title={kilogram ? "O preço é por quilo e o PDV pede o peso no lançamento." : "Só para a unidade KG (quilograma)."}
      >
        <input
          type="checkbox"
          name="soldByWeight"
          checked={kilogram && weight}
          onChange={(event) => setWeight(event.target.checked)}
          disabled={disabled || !kilogram}
        />
        Vendido por peso
      </label>
    </>
  );
}

export interface BarcodeRow {
  id: string;
  code: string;
  is_internal: boolean;
  is_primary: boolean;
  sends_to_supplier: boolean;
  scan_enabled: boolean;
  fraction_quantity: string | null;
  effective_fraction: string;
  channels: string[];
}

/** O banco devolve 1.000, que em português se lê como mil. */
const fractionText = (value: string | number | null | undefined) =>
  value === null || value === undefined
    ? ""
    : Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 3, useGrouping: false });

/** Só a subcategoria pode ser escolhida, mostrando o caminho inteiro. */
function subcategoryOptions(categories: CategoryRow[]) {
  const byId = new Map(categories.map((category) => [category.id, category]));
  const path = (category: CategoryRow): string => {
    const parent = category.parent_id ? byId.get(category.parent_id) : undefined;
    return parent ? `${path(parent)} > ${category.name}` : category.name;
  };
  return categories
    .filter((category) => category.level === 3)
    .map((category) => ({ id: category.id, label: path(category) }))
    .sort((a, b) => a.label.localeCompare(b.label, "pt-BR"));
}

function GroupSelect({
  label,
  name,
  kind,
  groups,
  value,
  disabled,
}: {
  label: string;
  name: string;
  kind: GroupRow["kind"];
  groups: GroupRow[];
  value?: string | null;
  disabled?: boolean;
}) {
  return (
    <label>
      {label}
      <select name={name} defaultValue={value ?? ""} disabled={disabled}>
        <option value="">Nenhum</option>
        {groups
          .filter((group) => group.kind === kind)
          .map((group) => (
            <option key={group.id} value={group.id}>
              {group.name}
            </option>
          ))}
      </select>
    </label>
  );
}

const DISPLAY_NAME_MAX = 200;

/** Nome de exibição na largura dos campos de baixo, com o nome, o fabricante e a marca do Catálogo. */
function NameFields({
  values,
  catalog,
  hasCatalog,
  disabled,
}: {
  values: ProductValues;
  catalog?: CatalogIdentity | null;
  hasCatalog: boolean;
  disabled?: boolean;
}) {
  const input = useRef<HTMLInputElement>(null);
  const [copied, setCopied] = useState(false);
  const catalogName = hasCatalog ? catalog?.name : null;

  return (
    <>
      <div className={fields.row}>
        <label className={fields.name}>
          Nome de exibição
          <input
            ref={input}
            name="displayName"
            required
            maxLength={DISPLAY_NAME_MAX}
            defaultValue={values.display_name ?? ""}
            onChange={() => setCopied(false)}
            disabled={disabled}
          />
        </label>
        {!hasCatalog && (
          <label>
            Fabricante
            <input
              name="ownManufacturer"
              maxLength={200}
              defaultValue={values.own_manufacturer ?? ""}
              disabled={disabled}
            />
          </label>
        )}
        {catalogName && !disabled && (
          <button
            type="button"
            onClick={() => {
              if (!input.current) return;
              input.current.value = catalogName.slice(0, DISPLAY_NAME_MAX);
              input.current.focus();
              setCopied(true);
            }}
          >
            Copiar nome do Catálogo
          </button>
        )}
      </div>
      {hasCatalog && catalog && (
        <dl className={fields.catalog}>
          <div>
            <dt>Nome no Catálogo</dt>
            <dd>{catalog.name ?? "Não informado"}</dd>
          </div>
          <div>
            <dt>Fabricante</dt>
            <dd>{catalog.manufacturer ?? "Não informado"}</dd>
          </div>
          <div>
            <dt>Marca</dt>
            <dd>{catalog.brand ?? "Não informada"}</dd>
          </div>
        </dl>
      )}
      <p role="status" className={styles.hint} hidden={!copied}>
        {copied && "Nome do Catálogo copiado para o campo. Falta salvar."}
      </p>
    </>
  );
}

function ProductFields({
  values,
  catalog,
  structure,
  hasCatalog,
  disabled,
}: {
  values: ProductValues;
  catalog?: CatalogIdentity | null;
  structure: ProductStructure;
  hasCatalog: boolean;
  disabled?: boolean;
}) {
  return (
    <>
      <KindSelect value={values.kind} locked={values.kind_locked} disabled={disabled} />
      <NameFields values={values} catalog={catalog} hasCatalog={hasCatalog} disabled={disabled} />
      <div className={fields.row}>
        <label className={fields.wide}>
          Subcategoria
          <select
            name="categoryId"
            defaultValue={values.category_id ?? ""}
            disabled={disabled}
          >
            <option value="">Nenhuma</option>
            {subcategoryOptions(structure.categories).map((option) => (
              <option key={option.id} value={option.id}>
                {option.label}
              </option>
            ))}
          </select>
        </label>
        <GroupSelect
          label="Grupo de comissão"
          name="commissionGroupId"
          kind="commission"
          groups={structure.groups}
          value={values.commission_group_id}
          disabled={disabled}
        />
        <GroupSelect
          label="Grupo de precificação"
          name="pricingGroupId"
          kind="pricing"
          groups={structure.groups}
          value={values.pricing_group_id}
          disabled={disabled}
        />
        <GroupSelect
          label="Grupo de preço (família)"
          name="priceFamilyId"
          kind="price_family"
          groups={structure.groups}
          value={values.price_family_id}
          disabled={disabled}
        />
        <GroupSelect
          label="Grupo de compra"
          name="purchaseGroupId"
          kind="purchase"
          groups={structure.groups}
          value={values.purchase_group_id}
          disabled={disabled}
        />
      </div>
      <div className={styles.inline}>
        <UnitFields units={structure.units} unit={values.unit} byWeight={values.sold_by_weight} disabled={disabled} />
        <label>
          Fracionamento
          <input
            name="fractionQuantity"
            inputMode="decimal"
            onBlur={formatDecimalOnBlur(QUANTITY)}
            size={8}
            defaultValue={fractionText(values.fraction_quantity ?? 1)}
            disabled={disabled}
          />
        </label>
        <label className={styles.check}>
          <input
            type="checkbox"
            name="usesPmc"
            defaultChecked={values.uses_pmc ?? false}
            disabled={disabled}
          />
          Respeita PMC
        </label>
        <label className={styles.check}>
          <input
            type="checkbox"
            name="onlineSaleBlocked"
            defaultChecked={values.online_sale_blocked ?? false}
            disabled={disabled}
          />
          Bloquear venda online
        </label>
      </div>
    </>
  );
}

/** Como o item do Catálogo foi achado no cadastro novo: vai para a auditoria do produto. */
export interface CatalogOrigin {
  source: "manual" | "barcode";
  kind: "search" | "lookup";
  query: string;
  resultCount: number;
}

export function CreateProductForm({
  values,
  catalog,
  catalogBarcodes,
  structure,
  origin,
  barcode = "",
}: {
  values: ProductValues;
  /** O item do Catálogo escolhido. */
  catalog?: CatalogIdentity | null;
  catalogBarcodes: string[];
  structure: ProductStructure;
  origin?: CatalogOrigin | null;
  /** Código já lido na busca automática, para o cadastro sem Catálogo. */
  barcode?: string;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(
    createProduct,
    {},
  );
  const hasCatalog = Boolean(values.catalog_product_id);

  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      {hasCatalog && (
        <input type="hidden" name="catalogProductId" value={values.catalog_product_id ?? ""} />
      )}
      {hasCatalog && origin && (
        <>
          <input type="hidden" name="catalogSource" value={origin.source} />
          <input type="hidden" name="lookupKind" value={origin.kind} />
          <input type="hidden" name="lookupQuery" value={origin.query} />
          <input type="hidden" name="lookupCount" value={origin.resultCount} />
        </>
      )}
      <ProductFields values={values} catalog={catalog} structure={structure} hasCatalog={hasCatalog} />
      <div className={styles.inline}>
        {catalogBarcodes.length > 0 ? (
          <label>
            Código de barras principal
            <select name="barcode" defaultValue={catalogBarcodes[0]}>
              {catalogBarcodes.map((code) => (
                <option key={code} value={code}>
                  {code}
                </option>
              ))}
            </select>
          </label>
        ) : (
          <>
            <label>
              Código de barras principal
              <input name="barcode" required maxLength={13} inputMode="numeric" pattern="[0-9]{1,13}" title="Só números, até 13 dígitos" defaultValue={barcode} />
            </label>
            <label className={styles.check}>
              <input type="checkbox" name="barcodeIsInternal" />
              Código interno da loja
            </label>
          </>
        )}
      </div>
      {catalogBarcodes.length > 1 && (
        <p className={styles.hint}>
          Os outros códigos deste item também entram no cadastro, se ainda não
          estiverem em outro produto.
        </p>
      )}
      <div>
        <button type="submit" disabled={pending}>
          Confirmar cadastro
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export function EditProductForm({
  values,
  catalog,
  structure,
  canManage,
  linkingTo,
  linkSource,
}: {
  values: ProductValues;
  /** O item do Catálogo do produto, ou o que está sendo vinculado. */
  catalog?: CatalogIdentity | null;
  structure: ProductStructure;
  canManage: boolean;
  linkingTo?: string | null;
  /** O vínculo veio da busca automática pelo código de barras. */
  linkSource?: "manual" | "barcode";
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(
    updateProduct,
    {},
  );
  const catalogId = linkingTo ?? values.catalog_product_id ?? "";

  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="id" value={values.id} />
      <input type="hidden" name="catalogProductId" value={catalogId} />
      {linkingTo && <input type="hidden" name="linking" value="1" />}
      {linkingTo && <input type="hidden" name="catalogSource" value={linkSource ?? "manual"} />}
      <ProductFields
        values={values}
        catalog={catalog}
        structure={structure}
        hasCatalog={Boolean(catalogId)}
        disabled={!canManage}
      />
      {canManage && (
        <div>
          <button type="submit" disabled={pending}>
            {linkingTo ? "Confirmar vínculo e salvar" : "Salvar"}
          </button>
        </div>
      )}
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          Produto salvo.
        </p>
      )}
    </form>
  );
}

/**
 * Códigos de barras do produto em tabela: um código por linha e cada parâmetro numa coluna.
 * Cada linha é um formulário próprio (os campos apontam para ele pelo atributo form), e a última
 * linha cadastra um código novo.
 */
export function BarcodeTable({
  productId,
  barcodes,
  channels,
  canManage,
}: {
  productId: string;
  barcodes: BarcodeRow[];
  channels: ChannelRow[];
  canManage: boolean;
}) {
  return (
    <div className={styles.tableWrap}>
      <table>
        <thead>
          <tr>
            <th>Código</th>
            <th>Principal</th>
            <th>Interno</th>
            <th>Leitura no PDV</th>
            <th>Envia ao fornecedor</th>
            {channels.map((channel) => (
              <th key={channel.id}>{channel.name}</th>
            ))}
            <th>Fracionamento</th>
            {canManage && <th>Ações</th>}
          </tr>
        </thead>
        <tbody>
          {barcodes.map((barcode) => (
            <BarcodeTableRow
              key={barcode.id}
              productId={productId}
              barcode={barcode}
              channels={channels}
              canManage={canManage}
            />
          ))}
          {barcodes.length === 0 && (
            <tr>
              <td colSpan={6 + channels.length + (canManage ? 1 : 0)}>Nenhum código de barras cadastrado.</td>
            </tr>
          )}
          {canManage && (
            <AddBarcodeRow
              productId={productId}
              channels={channels}
              productFraction={barcodes.find((barcode) => !barcode.fraction_quantity)?.effective_fraction ?? null}
            />
          )}
        </tbody>
      </table>
    </div>
  );
}

/** Fracionamento que vale quando o código não tem o próprio, mostrado apagado dentro do campo. */
const inheritedFraction = (value: BarcodeRow["effective_fraction"] | null) =>
  value === null ? "Do produto" : `${fractionText(value)} (do produto)`;

/** Marca de sim/não numa célula, para quem só pode ver. */
const yesNo = (value: boolean) => (value ? "Sim" : "Não");

function BarcodeTableRow({
  productId,
  barcode,
  channels,
  canManage,
}: {
  productId: string;
  barcode: BarcodeRow;
  channels: ChannelRow[];
  canManage: boolean;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(changeBarcode, {});
  const form = `barcode-${barcode.id}`;
  const check = (name: string, label: string, checkedValue: boolean, value?: string) =>
    canManage ? (
      <input
        type="checkbox"
        form={form}
        name={name}
        value={value}
        aria-label={`${label} do código ${barcode.code}`}
        defaultChecked={checkedValue}
      />
    ) : (
      yesNo(checkedValue)
    );

  return (
    <tr>
      <td>
        <strong>{barcode.code}</strong>
      </td>
      <td>{barcode.is_primary ? <span className={`${styles.badge} ${styles.active}`}>Principal</span> : "—"}</td>
      <td>{barcode.is_internal ? <span className={`${styles.badge} ${styles.offline}`}>Interno</span> : "—"}</td>
      <td>{check("scanEnabled", "Leitura no PDV", barcode.scan_enabled)}</td>
      <td>{check("sendsToSupplier", "Envia ao fornecedor", barcode.sends_to_supplier)}</td>
      {channels.map((channel) => (
        <td key={channel.id}>
          {check("channels", channel.name, barcode.channels.includes(channel.id), channel.id)}
        </td>
      ))}
      <td>
        {canManage ? (
          <input
            form={form}
            name="fractionQuantity"
            inputMode="decimal"
            onBlur={formatDecimalOnBlur(QUANTITY)}
            size={14}
            placeholder={inheritedFraction(barcode.effective_fraction)}
            aria-label={`Fracionamento próprio do código ${barcode.code}`}
            defaultValue={fractionText(barcode.fraction_quantity)}
          />
        ) : (
          fractionText(barcode.fraction_quantity) || inheritedFraction(barcode.effective_fraction)
        )}
      </td>
      {canManage && (
        <td>
          <form id={form} action={action} onSubmit={keepValues(action)} className={styles.inline}>
            <input type="hidden" name="id" value={barcode.id} />
            <input type="hidden" name="productId" value={productId} />
            <button type="submit" name="intent" value="save" disabled={pending}>
              Salvar
            </button>
            {!barcode.is_primary && (
              <>
                <button type="submit" name="intent" value="primary" disabled={pending}>
                  Tornar principal
                </button>
                <button type="submit" name="intent" value="remove" className={styles.danger} disabled={pending}>
                  Remover
                </button>
              </>
            )}
          </form>
          <ErrorNotice error={state.error} />
        </td>
      )}
    </tr>
  );
}

/** Última linha da tabela: cadastra um código novo com os mesmos parâmetros das colunas. */
function AddBarcodeRow({
  productId,
  channels,
  productFraction,
}: {
  productId: string;
  channels: ChannelRow[];
  /** Fracionamento do produto, que vale para o código sem o próprio; vazio quando a tela não sabe. */
  productFraction: BarcodeRow["effective_fraction"] | null;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(addBarcode, {});
  const ref = useRef<HTMLFormElement>(null);
  const form = `barcode-new-${productId}`;
  useEffect(() => {
    if (state.done) ref.current?.reset();
  }, [state]);

  return (
    <tr>
      <td>
        <input form={form} name="code" required maxLength={13} inputMode="numeric" pattern="[0-9]{1,13}" title="Só números, até 13 dígitos" size={16} placeholder="Novo código" aria-label="Novo código de barras" />
      </td>
      <td>—</td>
      <td>
        <input form={form} type="checkbox" name="isInternal" aria-label="Código interno da loja" />
      </td>
      <td>
        <input form={form} type="checkbox" name="scanEnabled" defaultChecked aria-label="Leitura no PDV do código novo" />
      </td>
      <td>
        <input form={form} type="checkbox" name="sendsToSupplier" defaultChecked aria-label="Envia ao fornecedor o código novo" />
      </td>
      {channels.map((channel) => (
        <td key={channel.id}>
          <input form={form} type="checkbox" name="channels" value={channel.id} aria-label={`${channel.name} no código novo`} />
        </td>
      ))}
      <td>
        <input
          form={form}
          name="fractionQuantity"
          inputMode="decimal"
          onBlur={formatDecimalOnBlur(QUANTITY)}
          size={14}
          placeholder={inheritedFraction(productFraction)}
          aria-label="Fracionamento próprio do código novo"
        />
      </td>
      <td>
        <form id={form} ref={ref} action={action} onSubmit={keepValues(action)}>
          <input type="hidden" name="productId" value={productId} />
          <button type="submit" disabled={pending}>
            Adicionar código
          </button>
        </form>
        <ErrorNotice error={state.error} />
      </td>
    </tr>
  );
}

/** Item da estrutura: renomear e excluir. */
/** O responsável do grupo de compra: obrigatório, só entre os usuários ativos. */
function ResponsibleSelect({ people, value, label }: { people: PersonOption[]; value?: string; label: string }) {
  return (
    <select name="responsibleUserId" required defaultValue={people.some((person) => person.id === value) ? value : ""} aria-label={label}>
      <option value="">Escolha o responsável</option>
      {people.map((person) => (
        <option key={person.id} value={person.id}>
          {person.name}
        </option>
      ))}
    </select>
  );
}

export function EntryRow({
  entity,
  id,
  name,
  canManage,
  people,
  responsible,
}: {
  entity: "category" | "group" | "channel";
  id: string;
  name: string;
  canManage: boolean;
  /** Só no grupo de compra: quem pode ser o responsável. */
  people?: PersonOption[];
  responsible?: GroupResponsible;
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(
    changeEntry,
    {},
  );

  const inactive = responsible && !responsible.active ? `${responsible.name} está inativo: escolha outro responsável.` : null;
  if (!canManage) {
    return (
      <p>
        {name}
        {responsible && `, responsável: ${responsible.name}${responsible.active ? "" : " (inativo)"}`}
      </p>
    );
  }

  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="entity" value={entity} />
      <input type="hidden" name="id" value={id} />
      <div className={styles.inline}>
        <input
          name="name"
          required
          maxLength={100}
          defaultValue={name}
          aria-label={`Nome de ${name}`}
        />
        {people && <ResponsibleSelect people={people} value={responsible?.userId} label={`Responsável por ${name}`} />}
        <button type="submit" name="intent" value="rename" disabled={pending}>
          {people ? "Salvar" : "Renomear"}
        </button>
        <button
          type="submit"
          name="intent"
          value="delete"
          // Sem responsável escolhido ainda dá para excluir.
          formNoValidate
          className={styles.danger}
          disabled={pending}
        >
          Excluir
        </button>
      </div>
      {inactive && <p className={styles.warning}>{inactive}</p>}
      <ErrorNotice error={state.error} />
    </form>
  );
}

const rangeText = (min: number, max: number) =>
  [min, max].map((value) => value.toLocaleString("pt-BR", { style: "currency", currency: "BRL" })).join(" a ");

/** Intervalo de alteração de preço de um nível da estrutura; vazio, vale o do nível de cima. */
export function PriceRangeForm({ category, inherited, canManage }: { category: CategoryRow; inherited: CategoryRow | null; canManage: boolean }) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(saveCategoryPriceRange, {});
  const { price_change_min: min, price_change_max: max } = category;
  const own = min != null && max != null;
  const above = inherited?.price_change_min != null && inherited.price_change_max != null
    ? `usa o de ${inherited.name}, ${rangeText(inherited.price_change_min, inherited.price_change_max)}` : "não definido";
  const summary = `Intervalo de preço: ${own ? rangeText(min, max) : above}`;
  if (!canManage) return own ? <p className={styles.hint}>{summary}</p> : null;
  const field = (value: number | null | undefined) => (value == null ? "" : value.toFixed(2).replace(".", ","));
  return (
    <details>
      <summary>{summary}</summary>
      <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
        <input type="hidden" name="id" value={category.id} />
        <div className={styles.inline}>
          <label>
            De (R$)
            <input key={`min-${min}`} name="min" inputMode="text" size={9} maxLength={12} placeholder="-2,50" defaultValue={field(min)} onBlur={formatDecimalOnBlur(SIGNED_MONEY)} />
          </label>
          <label>
            Até (R$)
            <input key={`max-${max}`} name="max" inputMode="text" size={9} maxLength={12} placeholder="0,10" defaultValue={field(max)} onBlur={formatDecimalOnBlur(SIGNED_MONEY)} />
          </label>
          <button type="submit" disabled={pending}>
            {pending ? "Salvando..." : "Salvar intervalo"}
          </button>
        </div>
        {state.problem && (
          <p className={styles.error} role="alert">
            {state.problem}
          </p>
        )}
        {state.done && (
          <p className={styles.success} role="status">
            Intervalo salvo.
          </p>
        )}
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

export function AddEntryForm({
  entity,
  label,
  parentId,
  kind,
  people,
}: {
  entity: "category" | "group" | "channel";
  label: string;
  parentId?: string;
  kind?: GroupRow["kind"];
  /** Só no grupo de compra: quem pode ser o responsável. */
  people?: PersonOption[];
}) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(
    createEntry,
    {},
  );
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done) form.current?.reset();
  }, [state]);

  return (
    <form ref={form} action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <input type="hidden" name="entity" value={entity} />
      {parentId && <input type="hidden" name="parentId" value={parentId} />}
      {kind && <input type="hidden" name="kind" value={kind} />}
      <div className={styles.inline}>
        <input name="name" required maxLength={100} placeholder={label} aria-label={label} />
        {people && <ResponsibleSelect people={people} label="Responsável" />}
        <button type="submit" disabled={pending}>
          Adicionar
        </button>
      </div>
      <ErrorNotice error={state.error} />
    </form>
  );
}
