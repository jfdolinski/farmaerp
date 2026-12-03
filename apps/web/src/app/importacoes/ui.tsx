"use client";

import { useRouter } from "next/navigation";
import { useEffect, useState } from "react";
import type { ApiError } from "@/lib/api";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import { completeImport, completePlatformImport, startImport, startPlatformImport } from "./actions";
import { fileSize } from "./labels";

/** A retaguarda repassa cada parte à API; o proxy do Next aceita até 10 MB por requisição. */
const MAX_PART = 8 * 1024 * 1024;
const MAX_FILE = 1024 * 1024 * 1024;
/** Formatos aceitos (o servidor confere o conteúdo). */
const ARCHIVE = /\.(zip|7z|rar|tar|tgz|tbz|tbz2|gz|bz2)$/i;
const ATTEMPTS = 3;

/** Erros que o envio mostra sem passar pela API; vêm prontos do servidor (ver uploadErrors). */
export interface UploadErrors {
  /** Sem conexão com a central. */
  connection: ApiError;
  /** Arquivo fora do formato ou do tamanho. */
  invalidFile: ApiError;
}

/** Envia uma parte; tenta de novo só quando a conexão cai (a API não chegou a responder). */
async function sendPart(base: string, id: string, part: number, blob: Blob, offline: ApiError): Promise<ApiError | null> {
  for (let attempt = 1; attempt <= ATTEMPTS; attempt += 1) {
    let response: Response;
    try {
      response = await fetch(`${base}/envio/${id}/${part}`, {
        method: "PUT",
        headers: { "Content-Type": "application/octet-stream" },
        body: blob,
      });
    } catch {
      if (attempt === ATTEMPTS) return offline;
      await new Promise((resolve) => setTimeout(resolve, 2000 * attempt));
      continue;
    }
    if (response.ok) return null;
    try {
      return (await response.json()) as ApiError;
    } catch {
      return offline;
    }
  }
  return offline;
}

/**
 * Escolha do .zip e envio em partes, com o andamento. Com `groupId`, é a Plataforma enviando o arquivo
 * de um cliente.
 */
export function ImportUploader({ groupId, errors }: { groupId?: string; errors: UploadErrors }) {
  const base = groupId ? "/plataforma/importacao" : "/importacoes";
  const router = useRouter();
  const [file, setFile] = useState<File | null>(null);
  const [sent, setSent] = useState(0);
  const [busy, setBusy] = useState(false);
  const [error, setError] = useState<ApiError | undefined>();

  // Fechar a página no meio do envio perde o que falta.
  useEffect(() => {
    if (!busy) return;
    const warn = (event: BeforeUnloadEvent) => event.preventDefault();
    window.addEventListener("beforeunload", warn);
    return () => window.removeEventListener("beforeunload", warn);
  }, [busy]);

  async function upload() {
    if (!file) return;
    setError(undefined);
    if (!ARCHIVE.test(file.name) || file.size < 1 || file.size > MAX_FILE) {
      setError(errors.invalidFile);
      return;
    }
    setBusy(true);
    setSent(0);
    try {
      const started = groupId
        ? await startPlatformImport(groupId, file.name, file.size)
        : await startImport(file.name, file.size);
      if (!started.ok) {
        if (started.error.code === "FA402")
          router.push(`/login?next=${encodeURIComponent(groupId ? "/plataforma" : base)}&expired=1`);
        setError(started.error);
        return;
      }
      const { id, partBytes } = started.data;
      const size = Math.min(partBytes, MAX_PART);
      let offset = 0;
      for (let part = 1; offset < file.size; part += 1) {
        const failure = await sendPart(base, id, part, file.slice(offset, offset + size), errors.connection);
        if (failure) {
          setError(failure);
          return;
        }
        offset = Math.min(offset + size, file.size);
        setSent(offset);
      }
      const done = groupId ? await completePlatformImport(id) : await completeImport(id);
      if (!done.ok) {
        setError(done.error);
        return;
      }
      router.push(`${base}/${id}`);
    } finally {
      setBusy(false);
    }
  }

  const percent = file && file.size > 0 ? Math.floor((sent / file.size) * 100) : 0;
  return (
    <div className={styles.stack}>
      <div className={styles.inline}>
        <label>
          Arquivo compactado com os XML (.zip, .rar, .7z, .tar, .tar.gz, .gz ou .bz2; até 1 GB)
          <input
            type="file"
            accept=".zip,.rar,.7z,.tar,.tgz,.gz,.bz2,.tbz2,application/zip,application/x-rar-compressed,application/vnd.rar,application/x-7z-compressed,application/x-tar,application/gzip,application/x-bzip2"
            disabled={busy}
            onChange={(event) => {
              setFile(event.target.files?.[0] ?? null);
              setSent(0);
              setError(undefined);
            }}
          />
        </label>
        <button type="button" disabled={!file || busy} onClick={() => void upload()}>
          {busy ? "Enviando..." : "Enviar e importar"}
        </button>
      </div>
      {file && (busy || sent > 0) && (
        <p className={styles.hint}>
          <progress max={100} value={percent} /> {percent}% · {fileSize(sent)} de {fileSize(file.size)}
          {busy && " · Não feche esta página até terminar o envio."}
        </p>
      )}
      <ErrorNotice error={error} />
    </div>
  );
}

/** Enquanto o arquivo está na fila ou sendo processado, atualiza a tela a cada 5 segundos. */
export function AutoRefresh() {
  const router = useRouter();
  useEffect(() => {
    const timer = setInterval(() => router.refresh(), 5000);
    return () => clearInterval(timer);
  }, [router]);
  return null;
}
