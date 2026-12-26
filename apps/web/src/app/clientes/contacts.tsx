"use client";

import { useActionState, useEffect, useState } from "react";
import { AddressFields } from "../address-fields";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { type CustomerFormState, removeCustomerContact, saveCustomerContact } from "./actions";

export interface CustomerAddress {
  id: string;
  label: "home" | "work" | "other";
  postal_code: string | null;
  street: string;
  street_number: string | null;
  complement: string | null;
  district: string | null;
  city: string;
  city_code: string | null;
  state: string;
  reference: string | null;
  is_primary: boolean;
}

export interface CustomerPhone {
  id: string;
  label: "mobile" | "home" | "work" | "other";
  number: string;
  whatsapp: boolean;
  is_primary: boolean;
}

export interface CustomerSocial {
  id: string;
  network: "instagram" | "facebook" | "whatsapp" | "telegram" | "tiktok" | "other";
  handle: string;
}

export interface CustomerContacts {
  addresses: CustomerAddress[];
  phones: CustomerPhone[];
  /** A API anterior não manda. */
  socials?: CustomerSocial[];
}

const ADDRESS_LABELS: Record<CustomerAddress["label"], string> = { home: "Casa", work: "Trabalho", other: "Outro" };
const PHONE_LABELS: Record<CustomerPhone["label"], string> = { mobile: "Celular", home: "Casa", work: "Trabalho", other: "Outro" };

const NETWORKS: Record<CustomerSocial["network"], string> = {
  instagram: "Instagram",
  facebook: "Facebook",
  whatsapp: "WhatsApp",
  telegram: "Telegram",
  tiktok: "TikTok",
  other: "Outra",
};

/** (41) 99999-0000 ou (41) 3333-4444. */
export function phoneText(digits: string): string {
  const match = /^(\d{2})(\d{4,5})(\d{4})$/.exec(digits);
  return match ? `(${match[1]}) ${match[2]}-${match[3]}` : digits;
}

/** Rua, número, complemento - bairro - cidade/UF (CEP). */
export function addressText(a: CustomerAddress): string {
  const first = [a.street, a.street_number].filter(Boolean).join(", ");
  const parts = [a.complement ? `${first}, ${a.complement}` : first, a.district, `${a.city}/${a.state}`].filter(Boolean);
  const cep = a.postal_code ? ` · CEP ${a.postal_code.slice(0, 5)}-${a.postal_code.slice(5)}` : "";
  return `${parts.join(" - ")}${cep}`;
}

/**
 * Endereços (Casa, Trabalho, Outro) e telefones (Celular, Casa, Trabalho, Outro) do cliente, com um
 * principal em cada lista. O principal é o que vai para a nota e aparece primeiro na entrega.
 */
export function CustomerContactsSection({
  customerId,
  contacts,
  canManage,
}: {
  customerId: string;
  contacts: CustomerContacts;
  canManage: boolean;
}) {
  const [editing, setEditing] = useState<string | null>(null);
  const socials = contacts.socials ?? [];
  return (
    <div className={styles.stack}>
      <h3>Endereços</h3>
      {contacts.addresses.length === 0 && <p className={styles.hint}>Nenhum endereço cadastrado.</p>}
      <ul className={styles.stack}>
        {contacts.addresses.map((address) => (
          <li key={address.id}>
            <strong>{ADDRESS_LABELS[address.label]}</strong>
            {address.is_primary && <span className={styles.hint}> · principal</span>}
            <div>{addressText(address)}</div>
            {address.reference && <div className={styles.hint}>Referência: {address.reference}</div>}
            {canManage && editing !== address.id && (
              <div className={styles.inline}>
                <button type="button" onClick={() => setEditing(address.id)}>
                  Alterar
                </button>
                <RemoveButton customerId={customerId} kind="address" contactId={address.id} />
              </div>
            )}
            {canManage && editing === address.id && (
              <AddressForm customerId={customerId} address={address} onDone={() => setEditing(null)} />
            )}
          </li>
        ))}
      </ul>
      {canManage &&
        (editing === "new-address" ? (
          <AddressForm customerId={customerId} onDone={() => setEditing(null)} />
        ) : (
          <div>
            <button type="button" onClick={() => setEditing("new-address")}>
              Incluir endereço
            </button>
          </div>
        ))}

      <h3>Telefones</h3>
      {contacts.phones.length === 0 && <p className={styles.hint}>Nenhum telefone cadastrado.</p>}
      <ul className={styles.stack}>
        {contacts.phones.map((phone) => (
          <li key={phone.id}>
            <strong>{PHONE_LABELS[phone.label]}</strong> {phoneText(phone.number)}
            {phone.whatsapp && <span className={styles.hint}> · WhatsApp</span>}
            {phone.is_primary && <span className={styles.hint}> · principal</span>}
            {canManage && editing !== phone.id && (
              <div className={styles.inline}>
                <button type="button" onClick={() => setEditing(phone.id)}>
                  Alterar
                </button>
                <RemoveButton customerId={customerId} kind="phone" contactId={phone.id} />
              </div>
            )}
            {canManage && editing === phone.id && <PhoneForm customerId={customerId} phone={phone} onDone={() => setEditing(null)} />}
          </li>
        ))}
      </ul>
      {canManage &&
        (editing === "new-phone" ? (
          <PhoneForm customerId={customerId} onDone={() => setEditing(null)} />
        ) : (
          <div>
            <button type="button" onClick={() => setEditing("new-phone")}>
              Incluir telefone
            </button>
          </div>
        ))}

      <h3>Redes sociais</h3>
      {socials.length === 0 && <p className={styles.hint}>Nenhuma rede social cadastrada.</p>}
      <ul className={styles.stack}>
        {socials.map((social) => (
          <li key={social.id}>
            <strong>{NETWORKS[social.network]}</strong> {social.handle}
            {canManage && editing !== social.id && (
              <div className={styles.inline}>
                <button type="button" onClick={() => setEditing(social.id)}>
                  Alterar
                </button>
                <RemoveButton customerId={customerId} kind="social" contactId={social.id} />
              </div>
            )}
            {canManage && editing === social.id && <SocialForm customerId={customerId} social={social} onDone={() => setEditing(null)} />}
          </li>
        ))}
      </ul>
      {canManage &&
        (editing === "new-social" ? (
          <SocialForm customerId={customerId} onDone={() => setEditing(null)} />
        ) : (
          <div>
            <button type="button" onClick={() => setEditing("new-social")}>
              Incluir rede social
            </button>
          </div>
        ))}
    </div>
  );
}

function AddressForm({ customerId, address, onDone }: { customerId: string; address?: CustomerAddress; onDone: () => void }) {
  const [state, action, pending] = useActionState<CustomerFormState, FormData>(saveCustomerContact, {});
  useEffect(() => {
    if (state.done) onDone();
  }, [state, onDone]);
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="customerId" value={customerId} />
      <input type="hidden" name="kind" value="address" />
      {address && <input type="hidden" name="contactId" value={address.id} />}
      <div className={styles.inline}>
        <label>
          Tipo
          <select name="label" defaultValue={address?.label ?? "home"}>
            <option value="home">Casa</option>
            <option value="work">Trabalho</option>
            <option value="other">Outro</option>
          </select>
        </label>
        <label>
          <input type="checkbox" name="isPrimary" defaultChecked={address?.is_primary ?? false} />
          Principal
        </label>
      </div>
      <AddressFields values={address ?? {}} required />
      <label>
        Ponto de referência
        <input name="reference" defaultValue={address?.reference ?? ""} maxLength={200} size={40} placeholder="Portão azul, ao lado da padaria" />
      </label>
      <ErrorNotice error={state.error} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar endereço"}
        </button>
        <button type="button" onClick={onDone}>
          Cancelar
        </button>
      </div>
    </form>
  );
}

function PhoneForm({ customerId, phone, onDone }: { customerId: string; phone?: CustomerPhone; onDone: () => void }) {
  const [state, action, pending] = useActionState<CustomerFormState, FormData>(saveCustomerContact, {});
  useEffect(() => {
    if (state.done) onDone();
  }, [state, onDone]);
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="customerId" value={customerId} />
      <input type="hidden" name="kind" value="phone" />
      {phone && <input type="hidden" name="contactId" value={phone.id} />}
      <div className={styles.inline}>
        <label>
          Tipo
          <select name="label" defaultValue={phone?.label ?? "mobile"}>
            <option value="mobile">Celular</option>
            <option value="home">Casa</option>
            <option value="work">Trabalho</option>
            <option value="other">Outro</option>
          </select>
        </label>
        <label>
          Número com DDD
          <input name="number" defaultValue={phone ? phoneText(phone.number) : ""} inputMode="tel" maxLength={20} required />
        </label>
        <label>
          <input type="checkbox" name="whatsapp" defaultChecked={phone?.whatsapp ?? false} />
          WhatsApp
        </label>
        <label>
          <input type="checkbox" name="isPrimary" defaultChecked={phone?.is_primary ?? false} />
          Principal
        </label>
      </div>
      <ErrorNotice error={state.error} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar telefone"}
        </button>
        <button type="button" onClick={onDone}>
          Cancelar
        </button>
      </div>
    </form>
  );
}

function SocialForm({ customerId, social, onDone }: { customerId: string; social?: CustomerSocial; onDone: () => void }) {
  const [state, action, pending] = useActionState<CustomerFormState, FormData>(saveCustomerContact, {});
  useEffect(() => {
    if (state.done) onDone();
  }, [state, onDone]);
  return (
    <form action={action} className={styles.stack}>
      <input type="hidden" name="customerId" value={customerId} />
      <input type="hidden" name="kind" value="social" />
      {social && <input type="hidden" name="contactId" value={social.id} />}
      <div className={styles.inline}>
        <label>
          Rede
          <select name="network" defaultValue={social?.network ?? "instagram"}>
            {Object.entries(NETWORKS).map(([value, name]) => (
              <option key={value} value={value}>
                {name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Número ou nickname
          <input name="handle" defaultValue={social?.handle ?? ""} maxLength={100} size={30} required />
        </label>
      </div>
      <ErrorNotice error={state.error} />
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Salvando..." : "Salvar rede social"}
        </button>
        <button type="button" onClick={onDone}>
          Cancelar
        </button>
      </div>
    </form>
  );
}

function RemoveButton({ customerId, kind, contactId }: { customerId: string; kind: "address" | "phone" | "social"; contactId: string }) {
  const [state, action, pending] = useActionState<CustomerFormState, FormData>(removeCustomerContact, {});
  return (
    <form action={action}>
      <input type="hidden" name="customerId" value={customerId} />
      <input type="hidden" name="kind" value={kind} />
      <input type="hidden" name="contactId" value={contactId} />
      <button type="submit" disabled={pending}>
        Tirar
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}
