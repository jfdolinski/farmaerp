"use client";

import { useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { keepValues } from "../shell/keep-values";
import styles from "../terminais/page.module.css";
import { type PaymentFormState, savePaymentForm } from "./actions";
import { PAYMENT_KINDS, RECEIPT_PRINT_OPTIONS, isCard, percentText } from "./kinds";
import { formatDecimalOnBlur, PERCENT } from "../shell/decimal-field";

export interface PaymentFormRow {
  id: string;
  name: string;
  kind: string;
  card_brand: string | null;
  asks_authorization: boolean;
  fee_percent: string | number;
  settlement_days: number;
  position: number;
  active: boolean;
  used: boolean;
  updated_at: string;
  can_manage: boolean;
  pix: PixAccount[];
  auto_print_check_coupon: boolean;
  receipt_print: string;
  in_cash_closing: boolean;
}

/** Conta que recebe o Pix por QR Code. Sem filial: a conta padrão de todas as filiais. */
export interface PixAccount {
  branch_id: string | null;
  branch_name?: string | null;
  pix_key: string;
  pix_name: string;
  pix_city: string;
}

export interface BranchOption {
  id: string;
  name: string;
}

const emptyAccount = (branchId: string | null): PixAccount => ({ branch_id: branchId, pix_key: "", pix_name: "", pix_city: "" });

/** Cadastro (sem row) ou edição de uma forma. Bandeira só aparece no cartão; autorização no cartão e no PIX. */
export function PaymentFormEditor({ row, branches = [] }: { row?: PaymentFormRow; branches?: BranchOption[] }) {
  const [state, action, pending] = useActionState<PaymentFormState, FormData>(savePaymentForm, {});
  const [kind, setKind] = useState(row?.kind ?? "credit_card");
  const [qrCode, setQrCode] = useState((row?.pix.length ?? 0) > 0);
  const [accounts, setAccounts] = useState<PixAccount[]>(row?.pix.length ? row.pix : [emptyAccount(null)]);
  const form = useRef<HTMLFormElement>(null);
  useEffect(() => {
    if (state.done && !row) form.current?.reset();
  }, [state, row]);
  // Usada numa venda, o tipo não muda (o banco recusa); vai escondido para a alteração.
  const kindLocked = row?.used ?? false;

  return (
    <form
      ref={form}
      action={action}
      onSubmit={keepValues(action)}
      onReset={() => {
        setKind(row?.kind ?? "credit_card");
        setQrCode((row?.pix.length ?? 0) > 0);
        setAccounts(row?.pix.length ? row.pix : [emptyAccount(null)]);
      }}
      className={styles.stack}
    >
      {row && <input type="hidden" name="id" value={row.id} />}
      {kindLocked && <input type="hidden" name="kind" value={row?.kind} />}
      <div className={styles.inline}>
        <label>
          Nome no caixa
          <input name="name" required minLength={2} maxLength={40} size={22} defaultValue={row?.name} />
        </label>
        <label>
          Tipo
          <select
            name={kindLocked ? undefined : "kind"}
            value={kind}
            disabled={kindLocked}
            onChange={(event) => setKind(event.target.value)}
            title={kindLocked ? "Já usada numa venda: o tipo não muda." : undefined}
          >
            {PAYMENT_KINDS.map((option) => (
              <option key={option.value} value={option.value}>
                {option.label} (NFC-e {option.nfce})
              </option>
            ))}
          </select>
        </label>
        {isCard(kind) && (
          <label>
            Bandeira fixa (opcional)
            <input name="card_brand" maxLength={30} size={12} placeholder="Ex.: Visa" defaultValue={row?.card_brand ?? ""} />
          </label>
        )}
        {(isCard(kind) || kind === "pix") && (
          <label className={styles.check}>
            <input type="checkbox" name="asks_authorization" defaultChecked={row?.asks_authorization ?? false} />
            Pede o código de autorização
          </label>
        )}
      </div>
      <label>
        Impressão do cupom ao finalizar a venda
        <select name="receipt_print" defaultValue={row?.receipt_print ?? "automatic"}>
          {RECEIPT_PRINT_OPTIONS.map(([value, label]) => (
            <option key={value} value={value}>
              {label}
            </option>
          ))}
        </select>
        <small>
          A nota é emitida do mesmo jeito; muda só a impressão. Com mais de uma forma na venda, vale a que imprime: automática,
          depois perguntar. O cupom pode ser reimpresso na consulta de vendas do caixa.
        </small>
      </label>
      <label className={styles.check}>
        <input type="checkbox" name="auto_print_check_coupon" defaultChecked={row?.auto_print_check_coupon ?? false} />
        Imprimir o cupom de conferência automaticamente (sai sempre que a venda for paga com esta forma, mesmo com a opção
        acima em perguntar ou não imprimir)
      </label>
      <div>
        <label className={styles.check}>
          {kind === "cash" ? (
            <input key="cash" type="checkbox" checked disabled readOnly />
          ) : (
            <input key="other" type="checkbox" name="in_cash_closing" defaultChecked={row?.in_cash_closing ?? true} />
          )}
          Faz parte do fechamento do caixa
        </label>
        <small className={styles.hint} style={{ display: "block", textAlign: "left" }}>
          {kind === "cash"
            ? "O dinheiro faz parte sempre, por causa do fundo de troco, das sangrias e dos suprimentos."
            : "Desmarcada, a forma não aparece no fechamento do PDV nem no Fechamento de caixa. Vale para os caixas ainda abertos; os já fechados não mudam. As vendas continuam em Vendas."}
        </small>
      </div>
      {kind === "pix" && (
        <label className={styles.check}>
          <input type="checkbox" checked={qrCode} onChange={(event) => setQrCode(event.target.checked)} />
          Receber por QR Code (o caixa mostra o QR com o valor para o cliente pagar pelo banco)
        </label>
      )}
      {kind === "pix" && qrCode && (
        <PixAccounts accounts={accounts} branches={branches} onChange={setAccounts} />
      )}
      {kind === "pix" && qrCode && (
        <input
          type="hidden"
          name="pix"
          value={JSON.stringify(
            accounts.map(({ branch_id, pix_key, pix_name, pix_city }) => ({ branch_id, pix_key, pix_name, pix_city })),
          )}
        />
      )}
      <div className={styles.inline}>
        <label>
          Taxa (%)
          <input name="fee_percent" inputMode="decimal" onBlur={formatDecimalOnBlur(PERCENT)} size={6} defaultValue={row ? percentText(row.fee_percent) : "0"} />
        </label>
        <label>
          Dias para receber
          <input name="settlement_days" inputMode="numeric" size={4} defaultValue={row?.settlement_days ?? 0} />
        </label>
        <label>
          Ordem no caixa
          <input name="position" inputMode="numeric" size={4} defaultValue={row?.position ?? 0} />
        </label>
        {row && (
          <label>
            Situação
            <select name="active" defaultValue={row.active ? "true" : "false"}>
              <option value="true">Ativa</option>
              <option value="false">Inativa</option>
            </select>
          </label>
        )}
        <button type="submit" disabled={pending}>
          {row ? "Salvar" : "Cadastrar"}
        </button>
      </div>
      <ErrorNotice error={state.error} />
      {state.done && <p className={styles.success}>{row ? "Forma de pagamento salva." : "Forma de pagamento cadastrada."}</p>}
    </form>
  );
}

/**
 * Contas do Pix por filial: a padrão (todas as filiais) e as próprias de cada filial. O caixa usa a
 * da filial dele; sem ela, a padrão.
 */
function PixAccounts({
  accounts,
  branches,
  onChange,
}: {
  accounts: PixAccount[];
  branches: BranchOption[];
  onChange: (accounts: PixAccount[]) => void;
}) {
  const used = new Set(accounts.map((account) => account.branch_id ?? ""));
  const free = [{ id: "", name: "Todas as filiais" }, ...branches].filter((branch) => !used.has(branch.id));
  const change = (index: number, patch: Partial<PixAccount>) =>
    onChange(accounts.map((account, i) => (i === index ? { ...account, ...patch } : account)));
  const branchName = (account: PixAccount) =>
    account.branch_id === null
      ? "Todas as filiais"
      : (branches.find((branch) => branch.id === account.branch_id)?.name ?? account.branch_name ?? "Filial");

  return (
    <div className={styles.stack}>
      <p className={styles.hint}>
        Cada caixa usa a conta da filial dele. Filial sem conta própria usa a de &quot;Todas as filiais&quot;; sem
        nenhuma, o Pix fica sem QR Code.
      </p>
      {accounts.map((account, index) => (
        <div key={account.branch_id ?? "todas"} className={styles.inline}>
          <label>
            Filial
            <select
              value={account.branch_id ?? ""}
              onChange={(event) => change(index, { branch_id: event.target.value || null })}
            >
              <option value={account.branch_id ?? ""}>{branchName(account)}</option>
              {free.map((branch) => (
                <option key={branch.id || "todas"} value={branch.id}>
                  {branch.name}
                </option>
              ))}
            </select>
          </label>
          <label>
            Chave Pix
            <input
              required
              maxLength={77}
              size={30}
              placeholder="E-mail, CPF/CNPJ, +55 e celular ou chave aleatória"
              data-keep-case
              value={account.pix_key}
              onChange={(event) => change(index, { pix_key: event.target.value })}
            />
          </label>
          <label>
            Nome de quem recebe
            <input
              required
              maxLength={25}
              size={25}
              value={account.pix_name}
              onChange={(event) => change(index, { pix_name: event.target.value })}
            />
            <small>Até 25 letras, sem acento no Pix.</small>
          </label>
          <label>
            Cidade de quem recebe
            <input
              required
              maxLength={15}
              size={15}
              value={account.pix_city}
              onChange={(event) => change(index, { pix_city: event.target.value })}
            />
            <small>Até 15 letras.</small>
          </label>
          <button type="button" onClick={() => onChange(accounts.filter((_, i) => i !== index))}>
            Tirar
          </button>
        </div>
      ))}
      {free.length > 0 && (
        <div>
          <button type="button" onClick={() => onChange([...accounts, emptyAccount(free[0].id || null)])}>
            Adicionar conta de outra filial
          </button>
        </div>
      )}
    </div>
  );
}
