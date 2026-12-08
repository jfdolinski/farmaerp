"use client";

import Link from "next/link";
import { useEffect, useRef, useState } from "react";
import { enterFromPdv } from "../auth-actions";
import login from "../login/login.module.css";

/** Lê o código do endereço, tira-o da barra e do histórico do navegador e pede a entrada. */
export function PdvEntry() {
  const started = useRef(false);
  const [failed, setFailed] = useState(false);
  useEffect(() => {
    if (started.current) return;
    started.current = true;
    const fragment = window.location.hash;
    window.history.replaceState(null, "", window.location.pathname);
    enterFromPdv(fragment).catch(() => setFailed(true));
  }, []);
  return failed ? (
    <p className={login.lead} role="alert">
      Não foi possível abrir a retaguarda agora. Tente de novo pelo PDV, ou <Link href="/login">entre com e-mail e senha</Link>.
    </p>
  ) : (
    <p className={login.lead} role="status">
      Entrando na sua conta...
    </p>
  );
}
