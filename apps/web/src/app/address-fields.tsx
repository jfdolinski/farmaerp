"use client";

import { useEffect, useRef, useState, type ReactNode } from "react";
import { STATES } from "./clientes/format";
import { lookupPostalCode, searchStreets, type PostalAddress } from "./address-actions";
import styles from "./terminais/page.module.css";

/** Valores do endereço como vêm da API (snake_case). */
export interface AddressValues {
  postal_code?: string | null;
  street?: string | null;
  street_number?: string | null;
  complement?: string | null;
  district?: string | null;
  city?: string | null;
  city_code?: string | null;
  state?: string | null;
}

const cepText = (digits: string) => (digits.length > 5 ? `${digits.slice(0, 5)}-${digits.slice(5, 8)}` : digits);

/**
 * Endereço para todos os formulários da retaguarda: o CEP preenche rua, bairro, cidade, código IBGE
 * e UF; sem CEP, a rua é procurada pelo nome na cidade informada. Os campos têm os nomes de sempre
 * (postalCode, street, streetNumber, complement, district, city, cityCode, state), então as ações
 * dos formulários não mudam. `children` entra no fim da segunda linha (região, inscrição...).
 */
export function AddressFields({
  values,
  disabled,
  required,
  children,
}: {
  values: AddressValues;
  disabled?: boolean;
  required?: boolean;
  children?: ReactNode;
}) {
  const [cep, setCep] = useState(cepText((values.postal_code ?? "").replace(/\D/g, "")));
  const [street, setStreet] = useState(values.street ?? "");
  const [district, setDistrict] = useState(values.district ?? "");
  const [city, setCity] = useState(values.city ?? "");
  const [cityCode, setCityCode] = useState(values.city_code ?? "");
  const [state, setState] = useState(values.state ?? "");
  const [notice, setNotice] = useState<string | null>(null);
  const [looking, setLooking] = useState(false);
  const [options, setOptions] = useState<PostalAddress[]>([]);
  const number = useRef<HTMLInputElement>(null);
  const lastCep = useRef(cep.replace(/\D/g, ""));
  const typedStreet = useRef(false);

  const fill = (address: PostalAddress) => {
    setCep(cepText(address.postal_code));
    lastCep.current = address.postal_code;
    if (address.street) setStreet(address.street);
    setDistrict(address.district ?? "");
    setCity(address.city);
    setCityCode(address.city_code ?? "");
    setState(address.state);
    setOptions([]);
    typedStreet.current = false;
    number.current?.focus();
  };

  const onCep = async (raw: string) => {
    const digits = raw.replace(/\D/g, "").slice(0, 8);
    setCep(cepText(digits));
    setNotice(null);
    if (digits.length !== 8 || digits === lastCep.current) return;
    lastCep.current = digits;
    setLooking(true);
    const result = await lookupPostalCode(digits);
    setLooking(false);
    if (result.ok) fill(result.data);
    else setNotice(`${result.error.message} ${result.error.action}`);
  };

  // Rua pelo nome, na cidade escolhida, enquanto digita (sem CEP).
  useEffect(() => {
    if (!typedStreet.current || street.trim().length < 3 || !/^\d{7}$/.test(cityCode) || !state || !city) {
      setOptions([]);
      return;
    }
    const timer = setTimeout(async () => {
      setOptions(await searchStreets({ state, city, cityCode, query: street }));
    }, 350);
    return () => clearTimeout(timer);
  }, [street, city, cityCode, state]);

  return (
    <>
      <div className={styles.inline}>
        <label>
          CEP
          <input
            name="postalCode"
            value={cep}
            onChange={(event) => void onCep(event.target.value)}
            inputMode="numeric"
            maxLength={9}
            size={10}
            placeholder="00000-000"
            disabled={disabled}
            aria-describedby="address-cep-notice"
          />
        </label>
        <label className={styles.suggestHost}>
          Rua
          <input
            name="street"
            value={street}
            onChange={(event) => {
              typedStreet.current = true;
              setStreet(event.target.value);
            }}
            onKeyDown={(event) => {
              if (event.key === "Escape") setOptions([]);
            }}
            maxLength={150}
            size={30}
            required={required}
            disabled={disabled}
            autoComplete="off"
          />
          {options.length > 0 && (
            <ul className={styles.suggestions} role="listbox" aria-label="Ruas encontradas">
              {options.map((option) => (
                <li key={option.postal_code}>
                  <button type="button" onClick={() => fill(option)}>
                    {option.street}
                    {option.district ? ` · ${option.district}` : ""} · {cepText(option.postal_code)}
                  </button>
                </li>
              ))}
            </ul>
          )}
        </label>
        <label>
          Número
          <input ref={number} name="streetNumber" defaultValue={values.street_number ?? ""} maxLength={20} size={6} disabled={disabled} />
        </label>
        <label>
          Complemento
          <input name="complement" defaultValue={values.complement ?? ""} maxLength={100} disabled={disabled} />
        </label>
      </div>
      {(looking || notice) && (
        <p id="address-cep-notice" className={notice ? styles.warning : styles.hint} role="status">
          {looking ? "Procurando o CEP..." : notice}
        </p>
      )}
      <div className={styles.inline}>
        <label>
          Bairro
          <input name="district" value={district} onChange={(event) => setDistrict(event.target.value)} maxLength={100} disabled={disabled} />
        </label>
        <label>
          Cidade
          <input
            name="city"
            value={city}
            onChange={(event) => setCity(event.target.value)}
            maxLength={100}
            required={required}
            disabled={disabled}
          />
        </label>
        <label>
          Código IBGE da cidade
          <input
            name="cityCode"
            value={cityCode}
            onChange={(event) => setCityCode(event.target.value.replace(/\D/g, "").slice(0, 7))}
            inputMode="numeric"
            maxLength={7}
            size={8}
            disabled={disabled}
          />
        </label>
        <label>
          Estado
          <select name="state" value={state} onChange={(event) => setState(event.target.value)} required={required} disabled={disabled}>
            <option value="">Selecione</option>
            {STATES.map((uf) => (
              <option key={uf} value={uf}>
                {uf}
              </option>
            ))}
          </select>
        </label>
        {children}
      </div>
      <p className={styles.hint}>Digite o CEP para preencher o endereço. Sem CEP, escolha a cidade e procure a rua pelo nome.</p>
    </>
  );
}
