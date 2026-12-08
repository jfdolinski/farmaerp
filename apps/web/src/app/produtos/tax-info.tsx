"use client";

import Link from "next/link";
import { useActionState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type ProductFormState, updateTaxInfo } from "./actions";
import { nbsText, ncmText, ORIGINS } from "./tax";

export interface TaxInfo {
  productId: string;
  service: boolean;
  catalogNcm: string | null;
  ownNcm: string | null;
  cest: string | null;
  catalogNbs: string | null;
  ownNbs: string | null;
  taxOrigin: number | null;
  catalogTaxOrigin: number | null;
}

const originLabel = (code: number) => `${code} · ${ORIGINS[code]}`;

/**
 * NCM, NBS e origem do cadastro. O que vem do Catálogo aparece sem edição; sem ele, a loja informa o
 * próprio. A origem digitada vale por cima da do Catálogo.
 */
export function ProductTaxInfo({ info, canManage }: { info: TaxInfo; canManage: boolean }) {
  const [state, action, pending] = useActionState<ProductFormState, FormData>(updateTaxInfo, {});
  const ncm = info.catalogNcm ?? info.ownNcm;
  const nbs = info.catalogNbs ?? info.ownNbs;
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="id" value={info.productId} />
      <div className={styles.inline}>
        {info.service ? (
          info.catalogNbs ? (
            <p>
              NBS <Link href={`/fiscal?aba=ncm&tipo=nbs&codigo=${info.catalogNbs}`}>{nbsText(info.catalogNbs)}</Link>{" "}
              <span className={styles.hint}>(do Catálogo)</span>
            </p>
          ) : (
            <label>
              NBS
              <input
                name="ownNbs"
                defaultValue={info.ownNbs ? nbsText(info.ownNbs) : ""}
                maxLength={12}
                size={14}
                placeholder="0.0000.00.00"
                disabled={!canManage}
              />
            </label>
          )
        ) : info.catalogNcm ? (
          <p>
            NCM <Link href={`/fiscal?aba=ncm&tipo=ncm&codigo=${info.catalogNcm}`}>{ncmText(info.catalogNcm)}</Link>{" "}
            <span className={styles.hint}>(do Catálogo)</span>
          </p>
        ) : (
          <label>
            NCM
            <input
              name="ownNcm"
              defaultValue={info.ownNcm ? ncmText(info.ownNcm) : ""}
              maxLength={10}
              size={12}
              placeholder="0000.00.00"
              disabled={!canManage}
            />
          </label>
        )}
        {!info.service && (
          <label>
            Origem da mercadoria
            <select name="taxOrigin" defaultValue={info.taxOrigin ?? ""} disabled={!canManage}>
              <option value="">
                {info.catalogTaxOrigin !== null
                  ? `Do Catálogo: ${originLabel(info.catalogTaxOrigin)}`
                  : "Não informada (vale a das notas de compra)"}
              </option>
              {ORIGINS.map((_, code) => (
                <option key={code} value={code}>
                  {originLabel(code)}
                </option>
              ))}
            </select>
          </label>
        )}
        {canManage && (
          <button type="submit" disabled={pending}>
            {pending ? "Salvando..." : "Salvar"}
          </button>
        )}
      </div>
      {!info.service && info.cest && <p className={styles.hint}>CEST do cadastro: {info.cest}. O que vale é o da regra do NCM.</p>}
      {!info.service && ncm && (
        <p className={styles.hint}>
          A tributação de cada filial vem da regra deste NCM no estado dela.{" "}
          <Link href={`/fiscal?aba=ncm&tipo=ncm&codigo=${ncm}`}>Ver as regras do NCM</Link>
        </p>
      )}
      {info.service && nbs && (
        <p className={styles.hint}>
          <Link href={`/fiscal?aba=ncm&tipo=nbs&codigo=${nbs}`}>Ver a NBS e as alíquotas por município</Link>
        </p>
      )}
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.hint} role="status">
          Salvo. A tributação abaixo já considera a mudança, e o caixa recebe na próxima sincronização.
        </p>
      )}
    </form>
  );
}
