import type { Metadata } from "next";
import { SuriFigure } from "../brand/suri-mark";
import login from "../login/login.module.css";
import { SignupForm } from "./form";

export const metadata: Metadata = { title: "Cadastre-se · Suri" };

/** Cadastro aberto, na entrada do sistema: mesma moldura da tela de entrada, sem a imagem. */
export default function SignupPage() {
  return (
    <main className={login.screen}>
      <span className={login.mark}>
        <SuriFigure className={login.figure} />
        suri
      </span>
      <section className={login.card} aria-labelledby="cadastro-titulo">
        <h1 id="cadastro-titulo">Cadastre-se</h1>
        <p className={login.lead}>Informe o CNPJ da farmácia e os seus dados de contato.</p>
        <SignupForm />
      </section>
    </main>
  );
}
