"use client";

import { getError } from "@farmaerp/error-catalog";
import { useActionState, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { MailState, saveAccount, savePassword, testAccount } from "./actions";

export interface MailAccount {
  address: string;
  smtp_host: string;
  smtp_port: number;
  imap_host: string;
  imap_port: number;
  password_set_at: string | null;
  send_corrections: boolean;
  fetch_invoices: boolean;
  send_purchases: boolean;
  last_test_at: string | null;
  last_test_ok: boolean | null;
  last_test_code: string | null;
  /** Senha recusada pelo servidor: leitura e envio parados até trocar a senha (ou por 6 horas). */
  auth_failed_at: string | null;
  inbox_last_run_at: string | null;
  inbox_last_code: string | null;
  inbox_next_at: string;
}

/** Servidores do Google (Gmail e Google Workspace), que vêm preenchidos. */
const GOOGLE = {
  smtpHost: "smtp.gmail.com",
  smtpPort: "587",
  imapHost: "imap.gmail.com",
  imapPort: "993",
};

/** Endereço, servidores e funções da conta da filial. */
export function AccountForm({
  branchId,
  account,
}: {
  branchId: string;
  account: MailAccount | null;
}) {
  const [state, run, pending] = useActionState<MailState, FormData>(
    saveAccount,
    {},
  );
  const [servers, setServers] = useState(
    account
      ? {
          smtpHost: account.smtp_host,
          smtpPort: String(account.smtp_port),
          imapHost: account.imap_host,
          imapPort: String(account.imap_port),
        }
      : GOOGLE,
  );
  const google = Object.entries(GOOGLE).every(
    ([key, value]) => servers[key as keyof typeof GOOGLE] === value,
  );
  const noPassword = !account?.password_set_at;
  return (
    <form action={run} className={styles.stack} autoComplete="off">
      <input type="hidden" name="branchId" value={branchId} />
      <label>
        Endereço de e-mail da filial
        <input
          name="address"
          type="email"
          required
          maxLength={254}
          defaultValue={account?.address ?? ""}
          placeholder="loja@gmail.com"
        />
      </label>
      <fieldset className={styles.fieldset}>
        <legend>Servidores</legend>
        <p className={styles.hint}>
          {google
            ? "Usando os servidores do Google (Gmail e Google Workspace)."
            : "Servidores informados à mão."}{" "}
          {!google && (
            <button type="button" onClick={() => setServers(GOOGLE)}>
              Usar os do Google
            </button>
          )}
        </p>
        <div className={styles.inline}>
          <label>
            Envio (SMTP)
            <input
              name="smtpHost"
              required
              maxLength={253}
              value={servers.smtpHost}
              onChange={(e) =>
                setServers({ ...servers, smtpHost: e.target.value })
              }
            />
          </label>
          <label>
            Porta
            <input
              name="smtpPort"
              required
              inputMode="numeric"
              size={6}
              value={servers.smtpPort}
              onChange={(e) =>
                setServers({ ...servers, smtpPort: e.target.value })
              }
            />
          </label>
          <label>
            Leitura (IMAP)
            <input
              name="imapHost"
              required
              maxLength={253}
              value={servers.imapHost}
              onChange={(e) =>
                setServers({ ...servers, imapHost: e.target.value })
              }
            />
          </label>
          <label>
            Porta
            <input
              name="imapPort"
              required
              inputMode="numeric"
              size={6}
              value={servers.imapPort}
              onChange={(e) =>
                setServers({ ...servers, imapPort: e.target.value })
              }
            />
          </label>
        </div>
      </fieldset>
      <fieldset className={styles.fieldset}>
        <legend>O que esta conta faz</legend>
        {noPassword && (
          <p className={styles.hint}>
            Informe a senha de app abaixo para poder ligar as funções.
          </p>
        )}
        <label className={styles.check}>
          <input
            type="checkbox"
            name="sendCorrections"
            defaultChecked={account?.send_corrections ?? false}
            disabled={noPassword}
          />
          Enviar os pedidos de carta de correção aos fornecedores
        </label>
        <label className={styles.check}>
          <input
            type="checkbox"
            name="fetchInvoices"
            defaultChecked={account?.fetch_invoices ?? false}
            disabled={noPassword}
          />
          Baixar o XML das notas de entrada que chegam por e-mail
        </label>
        <label className={styles.check}>
          <input
            type="checkbox"
            name="sendPurchases"
            defaultChecked={account?.send_purchases ?? false}
            disabled={noPassword}
          />
          Enviar as compras aos clientes que autorizaram (LGPD)
        </label>
      </fieldset>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar a conta"}
        </button>
      </div>
      {state.done && !state.error && (
        <p className={styles.success}>Conta salva.</p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Senha de app do Google: guardada cifrada na central; a tela só diz quando foi informada. */
export function PasswordForm({
  branchId,
  setAt,
}: {
  branchId: string;
  setAt: string | null;
}) {
  const [state, run, pending] = useActionState<MailState, FormData>(
    savePassword,
    {},
  );
  return (
    <form action={run} className={styles.stack} autoComplete="off">
      <input type="hidden" name="branchId" value={branchId} />
      <label>
        {setAt ? "Trocar a senha de app" : "Senha de app"}
        <input
          name="password"
          type="password"
          required
          maxLength={200}
          autoComplete="new-password"
          placeholder="xxxx xxxx xxxx xxxx"
        />
      </label>
      <p className={styles.hint}>
        No Google: Conta Google &gt; Segurança &gt; Verificação em duas etapas
        ligada &gt; Senhas de app. Cole a senha de 16 letras (os espaços podem
        ficar). Ela fica cifrada na central e não aparece de novo.
      </p>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar a senha"}
        </button>
      </div>
      {state.done && !state.error && (
        <p className={styles.success}>Senha salva. Teste a conexão.</p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Entra no envio e na leitura com a conta salva e mostra o resultado em palavras. */
export function TestButton({ branchId }: { branchId: string }) {
  const [state, run, pending] = useActionState<MailState, FormData>(
    testAccount,
    {},
  );
  const failure =
    state.test && !state.test.ok && state.test.code
      ? getError(state.test.code)
      : null;
  return (
    <form action={run} className={styles.stack}>
      <input type="hidden" name="branchId" value={branchId} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Testando..." : "Testar conexão"}
        </button>
      </div>
      {state.test?.ok && (
        <p className={styles.success}>
          Conexão funcionando: o envio e a leitura entraram na conta.
        </p>
      )}
      {failure && (
        <div className={styles.error} role="alert">
          <strong>
            {state.test?.step === "imap"
              ? "Leitura (IMAP): "
              : "Envio (SMTP): "}
            {failure.message}
          </strong>
          <span>{failure.action}</span>
          <small>Código {state.test?.code}</small>
        </div>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}
