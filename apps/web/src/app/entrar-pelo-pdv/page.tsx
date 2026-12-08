import type { Metadata } from "next";
import { SuriFigure } from "../brand/suri-mark";
import login from "../login/login.module.css";
import { PdvEntry } from "./entry";

export const metadata: Metadata = { title: "Entrando · Suri", robots: { index: false }, referrer: "no-referrer" };

/**
 * Entrada pelo atalho do PDV. O código de uso único chega no fragmento do endereço (depois do #),
 * que o navegador não manda ao servidor: quem o lê é a própria página, e só então o troca pela sessão.
 */
export default function PdvEntryPage() {
  return (
    <main className={login.screen}>
      <span className={login.mark}>
        <SuriFigure className={login.figure} />
        suri
      </span>
      <section className={login.card} aria-labelledby="entrando-titulo">
        <h1 id="entrando-titulo">Abrindo a retaguarda</h1>
        <PdvEntry />
      </section>
    </main>
  );
}
