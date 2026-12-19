"use client";

/* eslint-disable @next/next/no-img-element -- o QR Code chega pronto, como imagem embutida */
import { useRouter } from "next/navigation";
import { useActionState, useEffect, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { connectNumber, disconnectNumber, resumeNumber, saveLimits, saveNotice, sendTest, type ConnectState, type WhatsappState } from "./actions";
import { NOTICES, type WhatsappBranch, type WhatsappNotice } from "./labels";

/** De quanto em quanto tempo a tela pergunta se o QR Code foi lido, e por quanto tempo espera. */
const POLL_MS = 5000;
const WAIT_MS = 3 * 60_000;

/** Liga o número da filial: mostra o QR Code e acompanha até o celular ler. */
export function ConnectPanel({ branchId, status }: { branchId: string; status: WhatsappBranch["status"] }) {
  const router = useRouter();
  const [state, setState] = useState<ConnectState>({});
  const [busy, setBusy] = useState(false);
  const [waiting, setWaiting] = useState(false);
  const [expired, setExpired] = useState(false);
  const started = useRef(0);

  async function ask() {
    const result = await connectNumber(branchId);
    setState(result);
    if (result.error || result.status === "connected") {
      setWaiting(false);
      if (!result.error) router.refresh();
    }
    return result;
  }

  async function start() {
    setBusy(true);
    setExpired(false);
    started.current = performance.now();
    const result = await ask();
    setBusy(false);
    setWaiting(!result.error && result.status === "connecting");
    // A situação da filial na tela acompanha ("aguardando a leitura").
    if (!result.error) router.refresh();
  }

  useEffect(() => {
    if (!waiting) return;
    const timer = setInterval(() => {
      if (performance.now() - started.current > WAIT_MS) {
        setWaiting(false);
        setExpired(true);
        return;
      }
      void ask();
    }, POLL_MS);
    return () => clearInterval(timer);
    // eslint-disable-next-line react-hooks/exhaustive-deps -- a espera recomeça só quando liga ou desliga
  }, [waiting]);

  return (
    <div className={styles.stack}>
      {!waiting && (
        <button type="button" onClick={() => void start()} disabled={busy}>
          {busy ? "Preparando..." : status === "connecting" || expired ? "Mostrar o QR Code de novo" : "Conectar o número"}
        </button>
      )}
      {waiting && (
        <>
          <p>
            No celular da filial, abra o WhatsApp, toque em <strong>Dispositivos conectados</strong> e em{" "}
            <strong>Conectar dispositivo</strong>, e aponte a câmera para o código abaixo.
          </p>
          {state.qrCode ? (
            <img src={state.qrCode} alt="QR Code para conectar o WhatsApp da filial" width={280} height={280} style={{ background: "#fff", padding: 8, borderRadius: 6 }} />
          ) : (
            <p className={styles.hint}>Gerando o QR Code...</p>
          )}
          <p className={styles.hint} role="status">
            Aguardando a leitura. O código se renova sozinho; esta tela avisa quando conectar.
          </p>
          <button type="button" onClick={() => setWaiting(false)}>
            Parar de esperar
          </button>
        </>
      )}
      {expired && <p className={styles.warning}>O código não foi lido a tempo. Peça o QR Code de novo quando estiver com o celular na mão.</p>}
      <ErrorNotice error={state.error} />
    </div>
  );
}

function BranchButton({ branchId, action, label, pendingLabel, confirmText }: {
  branchId: string;
  action: (previous: WhatsappState, form: FormData) => Promise<WhatsappState>;
  label: string;
  pendingLabel: string;
  confirmText?: string;
}) {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(action, {});
  return (
    <form
      action={run}
      onSubmit={(event) => {
        if (confirmText && !window.confirm(confirmText)) event.preventDefault();
      }}
    >
      <input type="hidden" name="branchId" value={branchId} />
      <button type="submit" disabled={pending}>
        {pending ? pendingLabel : label}
      </button>
      <ErrorNotice error={state.error} />
    </form>
  );
}

export const DisconnectButton = ({ branchId }: { branchId: string }) => (
  <BranchButton
    branchId={branchId}
    action={disconnectNumber}
    label="Desconectar o número"
    pendingLabel="Desconectando..."
    confirmText="Desconectar o número desta filial? As mensagens na fila esperam até conectar de novo."
  />
);

export const ResumeButton = ({ branchId }: { branchId: string }) => (
  <BranchButton branchId={branchId} action={resumeNumber} label="Retomar o envio agora" pendingLabel="Retomando..." />
);

/** Ritmo de envio e de quem é o número da filial. */
export function LimitsForm({ branch, others }: { branch: WhatsappBranch; others: { id: string; name: string }[] }) {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(saveLimits, {});
  const [uses, setUses] = useState(branch.uses_branch_id ?? "");
  return (
    <form action={run} className={styles.stack}>
      <input type="hidden" name="branchId" value={branch.branch_id} />
      {(others.length > 0 || branch.uses_branch_id) && (
        <label>
          Número usado por esta filial
          <select name="usesBranchId" value={uses} onChange={(event) => setUses(event.target.value)}>
            <option value="">Número próprio</option>
            {branch.uses_branch_id && !others.some((other) => other.id === branch.uses_branch_id) && (
              <option value={branch.uses_branch_id}>O de {branch.uses_branch_name}</option>
            )}
            {others.map((other) => (
              <option key={other.id} value={other.id}>
                O de {other.name}
              </option>
            ))}
          </select>
        </label>
      )}
      {uses ? (
        <>
          <p className={styles.hint}>As mensagens desta filial saem pelo número da outra, no ritmo e no horário dela.</p>
          {["hourlyLimit", "dailyLimit", "intervalSeconds", "windowStart", "windowEnd"].map((field) => (
            <input
              key={field}
              type="hidden"
              name={field}
              value={String({ hourlyLimit: branch.hourly_limit, dailyLimit: branch.daily_limit, intervalSeconds: branch.interval_seconds, windowStart: branch.window_start, windowEnd: branch.window_end }[field])}
            />
          ))}
        </>
      ) : (
        <div className={styles.grid}>
          <label>
            Mensagens por hora (até 200)
            <input name="hourlyLimit" inputMode="numeric" required maxLength={3} defaultValue={branch.hourly_limit} />
          </label>
          <label>
            Mensagens por dia (até 2000)
            <input name="dailyLimit" inputMode="numeric" required maxLength={4} defaultValue={branch.daily_limit} />
          </label>
          <label>
            Segundos entre uma mensagem e outra (5 a 3600)
            <input name="intervalSeconds" inputMode="numeric" required maxLength={4} defaultValue={branch.interval_seconds} />
          </label>
          <label>
            Envia a partir das
            <input name="windowStart" type="time" required defaultValue={branch.window_start} />
          </label>
          <label>
            Envia até as
            <input name="windowEnd" type="time" required defaultValue={branch.window_end} />
          </label>
        </div>
      )}
      <button type="submit" disabled={pending}>
        {pending ? "Gravando..." : "Gravar"}
      </button>
      {state.done && (
        <p className={styles.success} role="status">
          Gravado.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Mensagem de teste: entra na fila e sai no ritmo da filial. */
export function TestForm({ branchId }: { branchId: string }) {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(sendTest, {});
  return (
    <form action={run} className={styles.stack} autoComplete="off">
      <input type="hidden" name="branchId" value={branchId} />
      <div className={styles.grid}>
        <label>
          Telefone com DDD
          <input name="phone" type="tel" required maxLength={20} placeholder="(41) 99999-0000" />
        </label>
        <label>
          Nome (opcional)
          <input name="name" maxLength={120} />
        </label>
      </div>
      <label>
        Mensagem
        <textarea data-keep-case name="text" required maxLength={4096} rows={3} defaultValue="Olá! Esta é uma mensagem de teste do Suri." />
      </label>
      <button type="submit" disabled={pending}>
        {pending ? "Colocando na fila..." : "Enviar teste"}
      </button>
      {state.done && (
        <p className={styles.success} role="status">
          Mensagem na fila. Acompanhe na aba Mensagens.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}

/** Um tipo de mensagem automática da filial: liga e desliga, dias e texto. */
export function NoticeForm({ branchId, notice }: { branchId: string; notice: WhatsappNotice }) {
  const [state, run, pending] = useActionState<WhatsappState, FormData>(saveNotice, {});
  const info = NOTICES[notice.kind];
  const [template, setTemplate] = useState(notice.template ?? notice.default_template);
  // Campos controlados: depois de um erro, o que a pessoa digitou continua na tela.
  const [enabled, setEnabled] = useState(notice.enabled);
  const [days, setDays] = useState(notice.days.join(", "));
  return (
    <form action={run} className={styles.stack}>
      <input type="hidden" name="branchId" value={branchId} />
      <input type="hidden" name="kind" value={notice.kind} />
      <p className={styles.hint}>{info.about}</p>
      <label className={styles.check}>
        <input type="checkbox" name="enabled" checked={enabled} onChange={(event) => setEnabled(event.target.checked)} />
        Enviar esta mensagem
      </label>
      {info.daysLabel && (
        <label>
          {info.daysLabel}
          <input name="days" required maxLength={30} value={days} onChange={(event) => setDays(event.target.value)} placeholder="3" data-keep-case />
        </label>
      )}
      <label>
        Texto da mensagem
        <textarea data-keep-case name="template" maxLength={1000} rows={4} value={template} onChange={(event) => setTemplate(event.target.value)} />
      </label>
      <p className={styles.hint}>
        O sistema troca {info.fields} pelos dados de cada mensagem. Escreva esses campos exatamente assim, com as
        chaves.
      </p>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Gravando..." : "Gravar"}
        </button>
        {template !== notice.default_template && (
          <button type="button" onClick={() => setTemplate(notice.default_template)}>
            Voltar ao texto padrão
          </button>
        )}
      </div>
      {state.done && (
        <p className={styles.success} role="status">
          Gravado.
        </p>
      )}
      <ErrorNotice error={state.error} />
    </form>
  );
}
