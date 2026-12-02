"use client";

import Link from "next/link";
import { type FormEvent, startTransition, useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type ConfirmState, confirmSignup, requestSignup, type SignupState } from "./actions";

/** Envia sem deixar o navegador limpar os campos: se um dado for recusado, o resto continua digitado. */
const keepValues = (action: (data: FormData) => void) => (event: FormEvent<HTMLFormElement>) => {
  event.preventDefault();
  const data = new FormData(event.currentTarget);
  startTransition(() => action(data));
};

/** Formulário do cadastro. Depois de enviado, some e fica só o aviso do que acontece a seguir. */
export function SignupForm() {
  const [state, action, pending] = useActionState<SignupState, FormData>(requestSignup, {});
  if (state.done) {
    return (
      <div className={styles.stack} role="status">
        <p className={styles.success}>Cadastro recebido.</p>
        <p>
          Se o CNPJ informado for de uma farmácia que já usa o Suri, você vai receber em alguns minutos um e-mail com o
          endereço para finalizar o cadastro. Confira também a caixa de spam.
        </p>
        <p>
          <Link href="/login">Voltar para a entrada</Link>
        </p>
      </div>
    );
  }
  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      <label>
        CNPJ da farmácia
        <input name="cnpj" required autoFocus inputMode="text" maxLength={18} placeholder="00.000.000/0000-00" autoComplete="off" />
      </label>
      <label>
        Seu nome
        <input name="name" required minLength={2} maxLength={120} autoComplete="name" />
      </label>
      <label>
        E-mail
        <input name="email" type="email" required maxLength={254} autoComplete="email" />
      </label>
      <label>
        WhatsApp, com DDD
        <input name="whatsapp" type="tel" required inputMode="tel" maxLength={20} placeholder="(00) 00000-0000" autoComplete="tel-national" />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Enviando..." : "Cadastrar"}
      </button>
      <ErrorNotice error={state.error} />
      <p className={styles.hint}>
        Usamos estes dados só para falar com você sobre este cadastro. O cadastro não dá acesso ao sistema.
      </p>
      <p className={styles.hint}>
        Já tem acesso? <Link href="/login">Entrar</Link>
      </p>
    </form>
  );
}

/**
 * Finalizar pelo link do e-mail. A confirmação só acontece no clique: programas de e-mail que abrem
 * os links sozinhos para conferir não finalizam o cadastro de ninguém.
 */
export function ConfirmForm({ token }: { token: string }) {
  const [state, action, pending] = useActionState<ConfirmState, FormData>(confirmSignup, {});
  if (state.name !== undefined) {
    return (
      <div className={styles.stack} role="status">
        <p className={styles.success}>Cadastro finalizado. Obrigado, {state.name}!</p>
        <p>Recebemos a sua confirmação. Entraremos em contato pelo e-mail ou pelo WhatsApp informados.</p>
      </div>
    );
  }
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="token" value={token} />
      <p>Falta só confirmar para finalizar o seu cadastro.</p>
      <button type="submit" disabled={pending}>
        {pending ? "Confirmando..." : "Finalizar cadastro"}
      </button>
      <ErrorNotice error={state.error} />
      {state.error && (
        <p className={styles.hint}>
          <Link href="/cadastro">Fazer o cadastro de novo</Link>
        </p>
      )}
    </form>
  );
}
