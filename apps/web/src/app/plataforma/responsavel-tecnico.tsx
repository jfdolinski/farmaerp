"use client";

import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import { clearCsrt, saveCsrt, saveTechnicalResponsible, type TechnicalResponsibleState } from "./actions";
import styles from "../terminais/page.module.css";

export interface TechnicalResponsibleData {
  responsible: { cnpj: string; contact: string; email: string; phone: string } | null;
  csrt: { state: string; csrt_id: number; updated_at: string }[];
  nfce_states: string[];
}

/**
 * UFs que já recusam a NF-e (modelo 55) sem o CSRT (NT 2018.005 v1.52, regra ZD07-10: PR desde 19/01/2026 em
 * homologação e 23/02/2026 em produção). Na NFC-e (modelo 65) a regra é "implementação futura".
 */
const CSRT_REQUIRED = ["PR"];

const UFS = [
  "AC", "AL", "AM", "AP", "BA", "CE", "DF", "ES", "GO", "MA", "MG", "MS", "MT", "PA", "PB", "PE", "PI", "PR", "RJ", "RN", "RO", "RR",
  "RS", "SC", "SE", "SP", "TO",
];

const formatCnpj = (value: string) => value.replace(/^([0-9A-Z]{2})([0-9A-Z]{3})([0-9A-Z]{3})([0-9A-Z]{4})(\d{2})$/, "$1.$2.$3/$4-$5");
const dateText = (value: string) => new Date(value).toLocaleDateString("pt-BR", { timeZone: "America/Sao_Paulo" });

function Saved({ state }: { state: TechnicalResponsibleState }) {
  if (state.error) return <ErrorNotice error={state.error} />;
  if (state.saved) return <p className={styles.success} role="status">{state.saved}</p>;
  return null;
}

function ResponsibleForm({ current }: { current: TechnicalResponsibleData["responsible"] }) {
  const [state, action, pending] = useActionState<TechnicalResponsibleState, FormData>(saveTechnicalResponsible, {});
  return (
    <form action={action} className={styles.stack}>
      <div className={styles.inline}>
        <label>
          CNPJ
          <input name="cnpj" required maxLength={18} size={20} defaultValue={current ? formatCnpj(current.cnpj) : ""} />
        </label>
        <label>
          Contato
          <input name="contact" required minLength={2} maxLength={60} size={26} defaultValue={current?.contact ?? ""} />
        </label>
        <label>
          E-mail
          <input name="email" type="email" required minLength={6} maxLength={60} size={28} defaultValue={current?.email ?? ""} />
        </label>
        <label>
          Telefone com DDD
          <input name="phone" required maxLength={20} size={16} inputMode="tel" defaultValue={current?.phone ?? ""} />
        </label>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar responsável"}
        </button>
      </div>
      <Saved state={state} />
    </form>
  );
}

function CsrtForm({ disabled }: { disabled: boolean }) {
  const [state, action, pending] = useActionState<TechnicalResponsibleState, FormData>(saveCsrt, {});
  return (
    <form action={action} className={styles.stack} autoComplete="off">
      <div className={styles.inline}>
        <label>
          UF
          <select name="state" required defaultValue="">
            <option value="" disabled>
              UF
            </option>
            {UFS.map((uf) => (
              <option key={uf} value={uf}>
                {uf}
              </option>
            ))}
          </select>
        </label>
        <label>
          Identificador (idCSRT)
          <input name="csrtId" required type="number" min={1} max={99} size={4} />
        </label>
        <label>
          CSRT
          <input name="csrt" required type="password" minLength={16} maxLength={36} size={38} pattern="[0-9A-Za-z]{16,36}" />
        </label>
        <button type="submit" disabled={pending || disabled}>
          {pending ? "Salvando..." : "Salvar CSRT"}
        </button>
      </div>
      <Saved state={state} />
    </form>
  );
}

function ClearCsrt({ state: uf }: { state: string }) {
  const [state, action, pending] = useActionState<TechnicalResponsibleState, FormData>(clearCsrt, {});
  return (
    <form action={action}>
      <input type="hidden" name="state" value={uf} />
      <button type="submit" disabled={pending} onClick={(event) => {
        if (!window.confirm(`Retirar o CSRT de ${uf}? As notas dessa UF saem sem ele e podem ser recusadas.`)) event.preventDefault();
      }}>
        Retirar
      </button>
      <Saved state={state} />
    </form>
  );
}

/** Aba "Responsável técnico" da plataforma: a identificação nas notas e o CSRT de cada UF. */
export function TechnicalResponsiblePanel({ data }: { data: TechnicalResponsibleData }) {
  const withCsrt = new Set(data.csrt.map((row) => row.state));
  const missing = data.nfce_states.filter((uf) => CSRT_REQUIRED.includes(uf) && !withCsrt.has(uf));
  return (
    <>
      <section className={styles.card}>
        <h2>Responsável técnico</h2>
        <p className={styles.hint}>
          A empresa responsável pelo sistema emissor, que vai em todas as notas (NFC-e e NF-e) de todos os clientes, no grupo
          infRespTec (NT 2018.005). A Sefaz usa estes dados para falar com quem cuida do sistema.
        </p>
        {!data.responsible && (
          <p className={styles.warning} role="status">
            Ainda sem cadastro: as notas saem sem o responsável técnico e o PR recusa (rejeição 972).
          </p>
        )}
        <ResponsibleForm current={data.responsible} />
      </section>
      <section className={styles.card}>
        <h2>CSRT por UF</h2>
        <p className={styles.hint}>
          Código de segurança que a Sefaz da UF fornece ao responsável técnico, no site dela (no PR, pelo serviço UPD do Portal
          Receita/PR, depois do cadastro de fornecedor e da credencial do sistema, NPF 063/2012). Na nota vai só o identificador e um
          resumo do código com a chave de acesso. O código fica guardado cifrado, desce cifrado para cada caixa e não aparece mais
          aqui depois de salvo. Salvar de novo na mesma UF troca o código.
        </p>
        {missing.length > 0 && (
          <p className={styles.warning} role="status">
            Sem CSRT em {missing.join(", ")}: lá a NF-e é recusada sem ele (rejeição 975). A NFC-e ainda sai sem o CSRT.
          </p>
        )}
        {data.csrt.length > 0 ? (
          <div className={styles.tableWrap}>
            <table>
              <thead>
                <tr>
                  <th>UF</th>
                  <th>Identificador</th>
                  <th>Desde</th>
                  <th></th>
                </tr>
              </thead>
              <tbody>
                {data.csrt.map((row) => (
                  <tr key={row.state}>
                    <td>{row.state}</td>
                    <td>{String(row.csrt_id).padStart(2, "0")}</td>
                    <td>{dateText(row.updated_at)}</td>
                    <td>
                      <ClearCsrt state={row.state} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        ) : (
          <p className={styles.hint}>Nenhum CSRT cadastrado.</p>
        )}
        {!data.responsible && <p className={styles.hint}>Salve antes o responsável técnico.</p>}
        <CsrtForm disabled={!data.responsible} />
      </section>
    </>
  );
}
