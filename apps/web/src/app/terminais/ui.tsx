"use client";

import { useActionState, useEffect, useRef, useState } from "react";
import { useRouter } from "next/navigation";
import { ErrorNotice } from "../error-notice";
import {
  ActionState,
  approveTerminal,
  changeTerminalStatus,
  setOfflineMinutes,
  setSaleSettings,
  setReturnDays,
  setMinMargin,
  setProfitBands,
  setAuthMethods,
  setFixedSeller,
  setTerminalProfile,
  setUpdateRing,
  claimPairing,
  LookupState,
  lookupPairing,
} from "./actions";
import styles from "./page.module.css";
import { ReasonInput } from "../shell/reason-input";

const REFRESH_INTERVAL_MS = 30_000;
const PLATFORM_LABELS: Record<string, string> = {
  windows: "Windows",
  linux: "Linux",
  android: "Android",
};

/**
 * Mantém o painel atualizado sem recarregar a página. Com a aba do navegador escondida não busca
 * nada; ao voltar para ela, atualiza na hora se já passou o intervalo.
 */
export function AutoRefresh() {
  const router = useRouter();
  useEffect(() => {
    let last = Date.now();
    const refresh = () => {
      last = Date.now();
      router.refresh();
    };
    const timer = setInterval(() => {
      if (document.visibilityState === "visible") refresh();
    }, REFRESH_INTERVAL_MS);
    const onVisible = () => {
      if (document.visibilityState === "visible" && Date.now() - last >= REFRESH_INTERVAL_MS) refresh();
    };
    document.addEventListener("visibilitychange", onVisible);
    return () => {
      clearInterval(timer);
      document.removeEventListener("visibilitychange", onVisible);
    };
  }, [router]);
  return null;
}

export interface Installer {
  version: string;
  size: number;
}

/** App de Android, com o endereço e o QR Code para abrir no aparelho. */
export interface AndroidApp extends Installer {
  url: string;
  qr: string;
}

export function AddTerminal({
  branches,
  installer,
  printServer,
  android,
  doorCounter,
}: {
  branches: { id: string; name: string }[];
  installer: Installer | null;
  printServer: Installer | null;
  /** PDV para Android, com o endereço e o QR Code para abrir no tablet. */
  android: AndroidApp | null;
  /** Suri Contador, do mesmo jeito. */
  doorCounter: AndroidApp | null;
}) {
  const [lookup, lookupAction, lookingUp] = useActionState<LookupState, FormData>(
    lookupPairing,
    {},
  );
  const [claim, claimAction, claiming] = useActionState<ActionState, FormData>(
    claimPairing,
    {},
  );
  const [dismissedCode, setDismissedCode] = useState<string>();
  const codeInput = useRef<HTMLInputElement>(null);

  const device =
    lookup.device && lookup.code !== dismissedCode ? lookup.device : undefined;

  // Depois de aceitar, volta para o início, pronto para o próximo terminal.
  useEffect(() => {
    if (claim.done && codeInput.current) {
      codeInput.current.value = "";
      codeInput.current.focus();
    }
  }, [claim]);
  const finished = claim.done && lookup.code === dismissedCode;

  return (
    <section className={styles.card}>
      <h2>Adicionar terminal</h2>
      {installer ? (
        <p className={styles.hint}>
          Computador novo?{" "}
          <a href="/terminais/instalador" className={styles.download}>
            Baixar o instalador do PDV (Windows)
          </a>{" "}
          versão {installer.version}, {Math.ceil(installer.size / 1024 / 1024)} MB.
        </p>
      ) : (
        <p className={styles.hint}>
          O instalador do PDV ainda não está disponível: peça para liberar uma versão em Versões.
        </p>
      )}
      {android ? (
        <div className={styles.android}>
          {/* eslint-disable-next-line @next/next/no-img-element -- QR Code gerado aqui mesmo (data:) */}
          <img src={android.qr} alt="QR Code para baixar o PDV no tablet" width={180} height={180} />
          <p className={styles.hint}>
            Tablet Android? Leia o código com a câmera dele, ou abra <strong>{android.url}</strong> no navegador do
            tablet, e instale o arquivo baixado. Também dá para{" "}
            <a href="/pdv-android" className={styles.download}>
              baixar o PDV para Android por aqui
            </a>
            . Versão {android.version}, {Math.ceil(android.size / 1024 / 1024)} MB.
          </p>
        </div>
      ) : (
        <p className={styles.hint}>
          O PDV para Android ainda não está disponível: peça para liberar uma versão em Versões.
        </p>
      )}
      {printServer && (
        <p className={styles.hint}>
          Impressoras num computador só, para todos os PDVs da loja?{" "}
          <a href="/terminais/suri-impressao" className={styles.download}>
            Baixar o Suri Impressão (Windows)
          </a>{" "}
          versão {printServer.version}, {Math.ceil(printServer.size / 1024 / 1024)} MB. Instale no computador das
          impressoras e, no PDV, escolha em Impressora o servidor de impressão da loja.
        </p>
      )}
      {doorCounter && (
        <div className={styles.android}>
          {/* eslint-disable-next-line @next/next/no-img-element -- QR Code gerado aqui mesmo (data:) */}
          <img src={doorCounter.qr} alt="QR Code para baixar o Suri Contador no celular" width={180} height={180} />
          <p className={styles.hint}>
            Medir o atendimento no balcão ou contar quem entra na loja com um celular Android? Leia o código com a câmera dele, ou abra{" "}
            <strong>{doorCounter.url}</strong> no navegador do celular, e instale o arquivo baixado. Também dá para{" "}
            <a href="/suri-contador" className={styles.download}>
              baixar o Suri Contador por aqui
            </a>
            . Versão {doorCounter.version}, {Math.ceil(doorCounter.size / 1024 / 1024)} MB. Depois de instalar, ligue o celular à filial
            com o código de Situação › Suri Contador. As versões novas ele mesmo baixa e oferece para instalar.
          </p>
        </div>
      )}
      <p className={styles.hint}>
        Abra o PDV no aparelho novo e digite aqui o código mostrado na tela.
      </p>

      <form action={lookupAction} className={styles.inline}>
        <label>
          Código
          <input
            ref={codeInput}
            name="code"
            defaultValue={lookup.code ?? ""}
            required
            maxLength={9}
            autoComplete="off"
            placeholder="K7M2-XQ9P"
            className={styles.codeInput}
          />
        </label>
        <button type="submit" disabled={lookingUp}>
          {lookingUp ? "Procurando..." : "Procurar aparelho"}
        </button>
      </form>
      <ErrorNotice error={lookup.error} />

      {device && (
        <form
          action={(form) => {
            setDismissedCode(lookup.code);
            claimAction(form);
          }}
          className={styles.device}
        >
          <input type="hidden" name="code" value={lookup.code} />
          <p>
            <strong>Confira se é este o aparelho:</strong>{" "}
            {device.deviceName} ({PLATFORM_LABELS[device.platform] ?? device.platform},
            versão {device.appVersion})
          </p>
          {device.keyStorage === "file" && (
            <p className={styles.warning}>
              Este aparelho guarda a chave em arquivo, com proteção menor, porque
              não tem chaveiro do sistema.
            </p>
          )}
          <div className={styles.inline}>
            <label>
              Filial
              <select name="branchId" required defaultValue="">
                <option value="" disabled>
                  Selecione
                </option>
                {branches.map((branch) => (
                  <option key={branch.id} value={branch.id}>
                    {branch.name}
                  </option>
                ))}
              </select>
            </label>
            <button type="submit" disabled={claiming}>
              Adicionar à filial
            </button>
          </div>
        </form>
      )}
      <ErrorNotice error={claim.error} />
      {finished && !claim.error && (
        <p className={styles.success} role="status">
          Terminal adicionado. Agora aprove-o na lista abaixo.
        </p>
      )}
    </section>
  );
}

export function ApproveForm({ id }: { id: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(
    approveTerminal,
    {},
  );
  return (
    <form action={action} className={styles.rowForm}>
      <input type="hidden" name="id" value={id} />
      <label>
        Nome
        <input name="name" required maxLength={100} placeholder="Caixa 1" />
      </label>
      <label>
        Perfil
        <select name="profile" required defaultValue="">
          <option value="" disabled>
            Selecione
          </option>
          <option value="quote">Orçamento</option>
          <option value="cashier">Caixa</option>
          <option value="self_service">Autoatendimento</option>
        </select>
      </label>
      <button type="submit" disabled={pending}>
        Aprovar
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

const ACTIONS = {
  block: { label: "Bloquear", confirm: "Confirmar bloqueio", danger: false },
  revoke: {
    label: "Revogar",
    confirm: "Revogar definitivamente",
    danger: true,
  },
} as const;

/** Ações que exigem motivo. Revogar não tem volta, por isso avisa antes. */
export function ReasonAction({
  id,
  action: kind,
  label,
}: {
  id: string;
  action: keyof typeof ACTIONS;
  label?: string;
}) {
  const [state, action, pending] = useActionState<ActionState, FormData>(
    changeTerminalStatus,
    {},
  );
  const config = ACTIONS[kind];
  return (
    <details className={styles.reason}>
      <summary>{label ?? config.label}</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <input type="hidden" name="action" value={kind} />
        {kind === "revoke" && (
          <p className={styles.warning}>
            Não tem volta: o aparelho precisará de um novo cadastro.
          </p>
        )}
        <label>
          Motivo
          <ReasonInput place="terminal.action" required />
        </label>
        <button
          type="submit"
          disabled={pending}
          className={config.danger ? styles.danger : undefined}
        >
          {config.confirm}
        </button>
        <ErrorNotice error={state.error} />
      </form>
    </details>
  );
}

/**
 * Tempo sem sincronizar para o PDV contar como sem internet (a venda com estoque negativo liberada fica
 * registrada com os minutos). A filial tem o padrão; o terminal pode ter uma exceção.
 */
export function OfflineMinutesForm({
  scope,
  id,
  current,
  inherited,
}: {
  scope: "branch" | "terminal";
  id: string;
  current: number | null;
  inherited?: number;
}) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setOfflineMinutes, {});
  return (
    <details className={styles.reason}>
      <summary>
        {scope === "branch"
          ? `Sem internet: após ${current} min`
          : current === null
            ? `Sem internet: ${inherited} min (da filial)`
            : `Sem internet: ${current} min (deste terminal)`}
      </summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="scope" value={scope} />
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>
          Com o saldo local zerado, o PDV só vende se estiver sem sincronizar há mais que este tempo, e com a
          autorização do gerente. A venda fica registrada como alerta.
        </p>
        <label>
          Minutos (5 a 1440)
          <input name="minutes" type="number" min={5} max={1440} defaultValue={current ?? undefined} required={scope === "branch"} />
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        {scope === "terminal" && current !== null && (
          <button type="submit" name="inherit" value="1" disabled={pending}>
            Usar o tempo da filial
          </button>
        )}
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

export interface SellerOption {
  branch_id: string;
  user_id: string;
  code: number;
  name: string;
}

/**
 * Vendedor padrão do terminal: a venda e o orçamento começam com ele, e o PDV não para pedindo o
 * vendedor. Sem padrão, o PDV pede o vendedor a cada venda.
 */
export function FixedSellerForm({
  id,
  current,
  currentName,
  options,
}: {
  id: string;
  current: string | null;
  currentName: string | null;
  options: SellerOption[];
}) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setFixedSeller, {});
  // O padrão atual pode ter perdido a permissão: continua na lista para não sumir sem aviso.
  const missing = current !== null && !options.some((option) => option.user_id === current);
  return (
    <details className={styles.reason}>
      <summary>Vendedor padrão: {current ? (currentName ?? "definido") : "nenhum"}</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <label>
          Vendedor padrão
          <select name="userId" defaultValue={current ?? ""}>
            <option value="">Nenhum (pede a cada venda)</option>
            {missing && <option value={current!}>{currentName ?? "Atual"} (sem permissão de venda)</option>}
            {options.map((option) => (
              <option key={option.user_id} value={option.user_id}>
                {option.code} · {option.name}
              </option>
            ))}
          </select>
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

const AUTH_METHOD_NAMES: Record<string, string> = { pin: "PIN", face: "Facial", fingerprint: "Digital" };

/** Formas de entrar aceitas no caixa. A digital espera o leitor. */
export function AuthMethodsForm({ id, current }: { id: string; current: string[] }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setAuthMethods, {});
  return (
    <details className={styles.reason}>
      <summary>Entrada: {current.map((method) => AUTH_METHOD_NAMES[method] ?? method).join(" e ")}</summary>
      <form action={action} className={styles.rowForm} key={current.join()}>
        <input type="hidden" name="id" value={id} />
        {["pin", "face"].map((method) => (
          <label key={method}>
            <input type="checkbox" name="methods" value={method} defaultChecked={current.includes(method)} />{" "}
            {AUTH_METHOD_NAMES[method]}
          </label>
        ))}
        <label>
          <input type="checkbox" disabled /> Digital (sem leitor configurado)
        </label>
        <small>
          A pessoa entra por uma forma marcada aqui e também no cadastro dela. Sem nenhuma em comum, o gerente libera.
        </small>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

/** Troca o perfil do terminal aprovado: o PDV muda de modo na próxima sincronização. */
export function ProfileForm({ id, current }: { id: string; current: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setTerminalProfile, {});
  return (
    <details className={styles.reason}>
      <summary>Mudar o perfil</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <label>
          Perfil
          <select name="profile" defaultValue={current}>
            <option value="cashier">Caixa</option>
            <option value="quote">Orçamento</option>
            <option value="self_service">Autoatendimento</option>
          </select>
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. O PDV muda de modo na próxima sincronização.</p>}
      </form>
    </details>
  );
}

/** Anel de atualização: os terminais de teste recebem a versão nova antes da rede. */
export function UpdateRingForm({ id, current }: { id: string; current: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setUpdateRing, {});
  return (
    <details className={styles.reason}>
      <summary>Atualização: {current === "test" ? "terminal de teste" : "rede"}</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <label>
          Recebe a versão nova
          <select name="ring" defaultValue={current}>
            <option value="test">Primeiro (terminal de teste)</option>
            <option value="general">Depois de liberada para a rede</option>
          </select>
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo.</p>}
      </form>
    </details>
  );
}

/** Prazo de devolução da filial: depois dele, só com a liberação de outra pessoa com a permissão. */
export function ReturnDaysForm({ id, days }: { id: string; days: number }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setReturnDays, {});
  return (
    <details className={styles.reason}>
      <summary>Devolução: {days === 0 ? "só no dia da venda" : `até ${days} ${days === 1 ? "dia" : "dias"} depois da venda`}</summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>
          Dentro do prazo, quem tem a permissão &ldquo;Fazer devolução&rdquo; faz sozinho. Depois do prazo, a devolução precisa da
          liberação de outra pessoa com a permissão.
        </p>
        <label>
          Prazo em dias (0 a 365)
          <input name="days" type="number" min={0} max={365} defaultValue={days} required />
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

/** Margem mínima da venda na filial: em branco fica desligada. */
export function MinMarginForm({ id, percent, release }: { id: string; percent: number | null; release: boolean }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setMinMargin, {});
  const shown = percent === null ? null : Number(percent).toLocaleString("pt-BR", { maximumFractionDigits: 2 });
  return (
    <details className={styles.reason}>
      <summary>
        {shown === null ? "Margem mínima desligada" : `Margem mínima de ${shown}% (${release ? "com liberação" : "sem liberação"})`}
      </summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>
          Conta sobre a venda inteira, depois dos descontos: (vendido − custo médio) ÷ vendido. O desconto do PBM não entra e o
          item sem custo conhecido fica fora. Abaixo do mínimo, o caixa trava no pagamento. O operador não vê custo nem margem.
        </p>
        <label>
          Margem mínima em % (em branco: desligada)
          <input name="percent" type="number" min={0.01} max={99.99} step={0.01} defaultValue={percent === null ? "" : Number(percent)} placeholder="ex.: 20" />
        </label>
        <label>
          <input name="release" type="checkbox" value="1" defaultChecked={release} />
          Aceitar a liberação de quem tem a permissão &ldquo;Liberar venda abaixo da margem mínima&rdquo;
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

/** Faixas da cor da lucratividade do item na filial: os três em branco deixam o indicador desligado. */
export function ProfitBandsForm({
  id,
  blue,
  green,
  yellow,
}: {
  id: string;
  blue: number | null;
  green: number | null;
  yellow: number | null;
}) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setProfitBands, {});
  const shown = (value: number | null) => Number(value).toLocaleString("pt-BR", { maximumFractionDigits: 2 });
  // Campos controlados: se a central recusar, o que foi digitado continua na tela para corrigir.
  const [typed, setTyped] = useState({
    blue: blue === null ? "" : String(Number(blue)),
    green: green === null ? "" : String(Number(green)),
    yellow: yellow === null ? "" : String(Number(yellow)),
  });
  const field = (name: "blue" | "green" | "yellow", label: string, placeholder: string) => (
    <label>
      {label}
      <input
        name={name}
        type="number"
        min={0.01}
        max={99.99}
        step={0.01}
        value={typed[name]}
        onChange={(event) => setTyped({ ...typed, [name]: event.target.value })}
        placeholder={placeholder}
      />
    </label>
  );
  return (
    <details className={styles.reason}>
      <summary>
        {blue === null
          ? "Cor da lucratividade desligada"
          : `Cor da lucratividade: azul a partir de ${shown(blue)}%, verde de ${shown(green)}%, amarelo de ${shown(yellow)}%`}
      </summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>
          No caixa e no orçamento, cada produto ganha uma cor pela margem entre o preço à vista (já com os descontos
          automáticos) e o custo médio: (preço − custo) ÷ preço. Abaixo do amarelo é vermelho, e vendido abaixo do custo
          fica preto. Produto sem custo conhecido fica sem cor. Só a cor aparece, nunca o custo nem a margem, para quem
          tem a permissão &ldquo;Ver a cor da lucratividade do item no caixa e no orçamento&rdquo;. Não aparece no
          autoatendimento. Em branco: desligado. Cada cor tem também um símbolo dentro da bolinha, para quem não distingue
          as cores: azul, ponto; verde, traço em pé; amarelo, traço deitado; vermelho, traço inclinado; preto, anel.
        </p>
        {field("blue", "Azul: margem a partir de (%)", "ex.: 40")}
        {field("green", "Verde: margem a partir de (%)", "ex.: 25")}
        {field("yellow", "Amarelo: margem a partir de (%)", "ex.: 10")}
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

/** Validade do orçamento e PIN do vendedor, por filial. */
export function SaleSettingsForm({ id, days, pin }: { id: string; days: number; pin: boolean }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(setSaleSettings, {});
  return (
    <details className={styles.reason}>
      <summary>
        {days === 0 ? "Orçamento vale até o fim do dia" : `Orçamento vale ${days} ${days === 1 ? "dia" : "dias"}`} ·{" "}
        {pin ? "vendedor digita o PIN" : "vendedor só com o código"}
      </summary>
      <form action={action} className={styles.rowForm}>
        <input type="hidden" name="id" value={id} />
        <p className={styles.hint}>
          A validade conta da data do orçamento e termina no fim do dia (0: só no dia). O vendedor se identifica com o
          código a cada orçamento e a cada venda; com o PIN ligado, ninguém usa o código de outro.
        </p>
        <label>
          Validade em dias (0 a 90)
          <input name="days" type="number" min={0} max={90} defaultValue={days} required />
        </label>
        <label>
          <input name="pin" type="checkbox" value="1" defaultChecked={pin} />
          Exigir o PIN do vendedor
        </label>
        <button type="submit" disabled={pending}>
          Salvar
        </button>
        <ErrorNotice error={state.error} />
        {state.done && <p role="status">Salvo. Chega ao PDV na próxima sincronização.</p>}
      </form>
    </details>
  );
}

export function UnblockButton({ id }: { id: string }) {
  const [state, action, pending] = useActionState<ActionState, FormData>(
    changeTerminalStatus,
    {},
  );
  return (
    <form action={action} className={styles.rowForm}>
      <input type="hidden" name="id" value={id} />
      <input type="hidden" name="action" value="unblock" />
      <button type="submit" disabled={pending}>
        Desbloquear
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}
