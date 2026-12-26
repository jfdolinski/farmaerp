"use client";

import {
  createContext,
  type CSSProperties,
  type KeyboardEvent,
  type ReactNode,
  useCallback,
  useContext,
  useEffect,
  useMemo,
  useRef,
  useState,
  useSyncExternalStore,
} from "react";
import { REASON_PLACES, type ReasonOption, type ReasonPlace, type ReasonPlaceCode, reasonsFor } from "../motivos-padrao/places";

/** De quem é a sessão (usuário e cliente): os motivos de um nunca aparecem para o outro. */
const Scope = createContext("");
export function ReasonScope({ id, children }: { id: string; children: ReactNode }) {
  return <Scope value={id}>{children}</Scope>;
}

const FRESH_MS = 60_000;
const NONE: ReasonOption[] = [];
const cache = new Map<string, { options: ReasonOption[]; at: number }>();
const waiting = new Set<string>();
const listeners = new Set<() => void>();

async function load(key: string, platform: boolean) {
  if (waiting.has(key) || Date.now() - (cache.get(key)?.at ?? 0) < FRESH_MS) return;
  waiting.add(key);
  try {
    const response = await fetch(`/api/motivos${platform ? "?plataforma=1" : ""}`);
    if (!response.ok) return;
    cache.set(key, { options: (await response.json()) as ReasonOption[], at: Date.now() });
    listeners.forEach((listener) => listener());
  } catch {
    // Sem os motivos padrão, o campo fica de digitar, como sempre foi.
  } finally {
    waiting.delete(key);
  }
}

/** O cadastro mudou: a próxima tela com motivo busca de novo. */
export const forgetReasons = () => cache.clear();

function useReasons(platform: boolean): ReasonOption[] {
  const key = `${useContext(Scope)}:${platform ? "plataforma" : "cliente"}`;
  const subscribe = useCallback(
    (listener: () => void) => {
      listeners.add(listener);
      void load(key, platform);
      return () => {
        listeners.delete(listener);
      };
    },
    [key, platform],
  );
  return useSyncExternalStore(
    subscribe,
    () => cache.get(key)?.options ?? NONE,
    () => NONE,
  );
}

const OTHER = "__outro";

/**
 * Campo de motivo de todas as telas: a lista dos motivos padrão da tela, com o padrão já marcado, e
 * "Outro motivo" para digitar. Sem motivo cadastrado, é só o campo de digitar. Vai dentro do <label>.
 *
 * O valor segue no formulário com o `name`. Tela que precisa dele no próprio estado recebe por
 * `onValue`; com `value`, quem manda é a tela (e o campo não vem preenchido).
 */
export function ReasonInput({
  place,
  name = "reason",
  value,
  onValue,
  onCommit,
  defaultValue = "",
  required,
  rows,
  size,
  autoFocus,
  disabled,
  form,
  placeholder,
  ariaLabel,
  onKeyDown,
  style,
  resetOn,
  noPreset = false,
  keepOnReset = false,
}: {
  place: ReasonPlaceCode;
  name?: string;
  value?: string;
  onValue?: (value: string) => void;
  /** Terminou de escolher ou de digitar. */
  onCommit?: (value: string) => void;
  defaultValue?: string;
  required?: boolean;
  /** Mais de uma linha para digitar. */
  rows?: number;
  size?: number;
  autoFocus?: boolean;
  disabled?: boolean;
  form?: string;
  placeholder?: string;
  ariaLabel?: string;
  onKeyDown?: (event: KeyboardEvent<HTMLElement>) => void;
  style?: CSSProperties;
  /** Mudou (e não é vazio): volta ao começo, como depois de salvar. */
  resetOn?: unknown;
  /** Alterando algo que já existe: o motivo vazio continua vazio. */
  noPreset?: boolean;
  /** Não limpa quando o formulário termina: recusado pela Sefaz, o motivo continua lá para tentar de novo. */
  keepOnReset?: boolean;
}) {
  const item: ReasonPlace = REASON_PLACES[place];
  const options = useReasons(item.platform ?? false);
  const { texts, preset } = useMemo(() => reasonsFor(options, place, item), [options, place, item]);
  const [typed, setTyped] = useState<string | null>(null);
  const [free, setFree] = useState(false);
  const [round, setRound] = useState(0);
  const [lastReset, setLastReset] = useState(resetOn);
  const hidden = useRef<HTMLInputElement>(null);
  const controlled = value !== undefined;
  const current = controlled ? value : (typed ?? (defaultValue || (noPreset ? "" : preset)));
  const writing = texts.length === 0 || free || (current !== "" && !texts.includes(current));

  const restart = useCallback(() => {
    setTyped(null);
    setFree(false);
    // O navegador limpa a lista por fora do React: desenha outra.
    setRound((n) => n + 1);
  }, []);
  if (lastReset !== resetOn) {
    setLastReset(resetOn);
    if (resetOn) restart();
  }
  useEffect(() => {
    const owner = hidden.current?.form;
    const onReset = () => (keepOnReset ? setRound((n) => n + 1) : restart());
    owner?.addEventListener("reset", onReset);
    return () => owner?.removeEventListener("reset", onReset);
  }, [restart, keepOnReset]);
  useEffect(() => {
    if (!controlled) onValue?.(current);
  }, [controlled, current, onValue]);

  const change = (next: string) => {
    if (controlled) onValue?.(next);
    else setTyped(next);
  };
  const field = {
    value: current,
    required,
    disabled,
    form,
    placeholder,
    style,
    onKeyDown,
    minLength: item.min > 1 ? item.min : undefined,
    maxLength: item.max,
    autoFocus: autoFocus || free,
    autoComplete: "off",
    "aria-label": texts.length > 0 ? "Escreva o motivo" : ariaLabel,
    onChange: (event: { target: { value: string } }) => change(event.target.value),
    onBlur: () => onCommit?.(current),
  };
  return (
    <>
      {texts.length > 0 && (
        <select
          key={round}
          value={writing ? OTHER : current}
          required={required}
          disabled={disabled}
          form={form}
          autoFocus={autoFocus}
          aria-label={ariaLabel}
          style={{ maxWidth: "100%", ...style }}
          onKeyDown={onKeyDown}
          onChange={(event) => {
            const next = event.target.value;
            setFree(next === OTHER);
            change(next === OTHER ? "" : next);
            if (next !== OTHER) onCommit?.(next);
          }}
        >
          <option value="">{required ? "Escolha o motivo" : "Sem motivo"}</option>
          {texts.map((text) => (
            <option key={text} value={text}>
              {text}
            </option>
          ))}
          <option value={OTHER}>Outro motivo...</option>
        </select>
      )}
      {writing && (rows ? <textarea {...field} rows={rows} /> : <input {...field} type="text" size={size} />)}
      <input ref={hidden} type="hidden" name={name} value={current} form={form} disabled={disabled} />
    </>
  );
}
