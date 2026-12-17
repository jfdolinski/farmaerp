import { isSafeApiPath } from "./api-path";
import { getError } from "@farmaerp/error-catalog";
import { cookies, headers } from "next/headers";
import { redirect } from "next/navigation";
import { SESSION_COOKIE } from "./session-cookie";

export interface ApiError {
  code: string;
  message: string;
  action: string;
  retryable: boolean;
  traceId: string | null;
  /** Detalhe que pode ir para a tela (ex.: o código e o motivo da Sefaz). */
  detail?: string;
}

/**
 * Erro do catálogo no formato que a tela mostra. O catálogo inteiro só existe no servidor: o
 * componente do navegador recebe pronto o erro de que precisa, em vez de carregar todas as mensagens.
 */
export function catalogError(code: string): ApiError {
  const entry = getError(code);
  return { code: entry.code, message: entry.message, action: entry.action, retryable: entry.retryable, traceId: null };
}

export type ApiResult<T> =
  | { ok: true; data: T }
  | { ok: false; error: ApiError };

export interface CurrentUser {
  userId: string;
  name: string;
  email: string | null;
  code: number;
  permissions: string[];
  mustChangePassword: boolean;
  platformAdmin?: boolean;
  /** Quando a API em uso foi construída (ISO). */
  apiBuild?: string | null;
  /** Administrador da plataforma dentro de um cliente. */
  viewing?: { groupName: string; endsAt: string; canChange: boolean };
}

/** Caminho recusado antes de sair daqui (ver isSafeApiPath): o mesmo erro de dado inválido da API. */
function invalidPath(): ApiError {
  const { code, message, action, retryable } = getError("FA005");
  return { code, message, action, retryable, traceId: null };
}

function unavailable(): ApiError {
  const { code, message, action, retryable } = getError("FA001");
  return { code, message, action, retryable, traceId: null };
}

/** O último endereço é o que o proxy do servidor viu, e não pode ser forjado pelo navegador. */
async function clientIp(): Promise<string | null> {
  const forwarded = (await headers()).get("x-forwarded-for");
  return forwarded?.split(",").at(-1)?.trim() || null;
}

/** Chama a API. Toda falha volta como erro do catálogo, pronto para mostrar. */
export async function apiFetch<T>(
  path: string,
  options: {
    method?: "GET" | "POST" | "PATCH" | "PUT" | "DELETE";
    body?: unknown;
    xml?: string;
    csv?: string;
    /** JSON grande (arquivo inteiro), com tipo próprio e limite maior na API. */
    bulk?: { type: string; body: unknown };
    /** Operações longas (planilha grande, aplicar o inventário). */
    timeoutMs?: number;
  } = {},
): Promise<ApiResult<T>> {
  if (!isSafeApiPath(path)) return { ok: false, error: invalidPath() };
  let response: Response;
  try {
    const apiUrl = process.env.API_URL ?? "http://127.0.0.1:3001";
    const token = (await cookies()).get(SESSION_COOKIE)?.value;
    const ip = await clientIp();
    response = await fetch(`${apiUrl}${path}`, {
      method: options.method ?? "GET",
      cache: "no-store",
      signal: AbortSignal.timeout(options.timeoutMs ?? 10_000),
      headers: {
        // O XML da nota e a planilha do inventário seguem como texto; o resto, como JSON.
        "Content-Type":
          options.xml !== undefined
            ? "application/xml"
            : options.csv !== undefined
              ? "text/csv"
              : (options.bulk?.type ?? "application/json"),
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        // O limite de tentativas precisa ver o IP de quem usa, não o da retaguarda.
        ...(ip ? { "X-Forwarded-For": ip } : {}),
      },
      body:
        options.xml ??
        options.csv ??
        (options.bulk !== undefined
          ? JSON.stringify(options.bulk.body)
          : options.body === undefined
            ? undefined
            : JSON.stringify(options.body)),
    });
  } catch {
    return { ok: false, error: unavailable() };
  }

  try {
    const payload: unknown = await response.json();
    return response.ok
      ? { ok: true, data: payload as T }
      : { ok: false, error: payload as ApiError };
  } catch {
    return { ok: false, error: unavailable() };
  }
}

/** Arquivo da API (o XML da nota, por exemplo), repassado como veio. */
export async function apiDownload(
  path: string,
  extraHeaders: Record<string, string> = {},
  timeoutMs = 10_000,
): Promise<Response> {
  if (!isSafeApiPath(path)) return Response.json(invalidPath(), { status: 422 });
  const apiUrl = process.env.API_URL ?? "http://127.0.0.1:3001";
  const token = (await cookies()).get(SESSION_COOKIE)?.value;
  const ip = await clientIp();
  try {
    return await fetch(`${apiUrl}${path}`, {
      cache: "no-store",
      signal: AbortSignal.timeout(timeoutMs),
      headers: {
        ...extraHeaders,
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(ip ? { "X-Forwarded-For": ip } : {}),
      },
    });
  } catch {
    return Response.json(unavailable(), { status: 503 });
  }
}

/** Parte binária de um arquivo (a importação das notas), enviada como veio. */
export async function apiUpload<T>(
  path: string,
  body: ArrayBuffer,
  contentType = "application/octet-stream",
): Promise<ApiResult<T>> {
  if (!isSafeApiPath(path)) return { ok: false, error: invalidPath() };
  const apiUrl = process.env.API_URL ?? "http://127.0.0.1:3001";
  const token = (await cookies()).get(SESSION_COOKIE)?.value;
  const ip = await clientIp();
  let response: Response;
  try {
    response = await fetch(`${apiUrl}${path}`, {
      method: "PUT",
      cache: "no-store",
      // Uma parte tem alguns MB: mais tempo que as outras chamadas.
      signal: AbortSignal.timeout(120_000),
      headers: {
        "Content-Type": contentType,
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(ip ? { "X-Forwarded-For": ip } : {}),
      },
      body,
    });
  } catch {
    return { ok: false, error: unavailable() };
  }
  try {
    const payload: unknown = await response.json();
    return response.ok ? { ok: true, data: payload as T } : { ok: false, error: payload as ApiError };
  } catch {
    return { ok: false, error: unavailable() };
  }
}

/**
 * Chamada crua à API com a sessão, para repassar arquivo em fluxo (sem guardar na memória): o corpo
 * do pedido segue como chega e a resposta volta para quem chamou repassar. `signal` é o de quem pediu:
 * se o navegador desiste (trocou o ponto do vídeo), a chamada à API também para.
 */
export async function apiStream(
  path: string,
  options: {
    method?: "GET" | "PUT";
    headers?: Record<string, string>;
    body?: ReadableStream<Uint8Array> | null;
    signal?: AbortSignal;
    timeoutMs?: number;
  } = {},
): Promise<Response> {
  if (!isSafeApiPath(path)) return Response.json(invalidPath(), { status: 422 });
  const apiUrl = process.env.API_URL ?? "http://127.0.0.1:3001";
  const token = (await cookies()).get(SESSION_COOKIE)?.value;
  const ip = await clientIp();
  const timeout = AbortSignal.timeout(options.timeoutMs ?? 10 * 60_000);
  try {
    return await fetch(`${apiUrl}${path}`, {
      method: options.method ?? "GET",
      cache: "no-store",
      signal: options.signal ? AbortSignal.any([options.signal, timeout]) : timeout,
      headers: {
        ...options.headers,
        ...(token ? { Authorization: `Bearer ${token}` } : {}),
        ...(ip ? { "X-Forwarded-For": ip } : {}),
      },
      // Corpo em fluxo exige `duplex` (ainda fora dos tipos do fetch).
      ...(options.body ? { body: options.body, duplex: "half" } : {}),
    } as RequestInit);
  } catch {
    return Response.json(unavailable(), { status: 503 });
  }
}

/** Só decide o que aparece na tela: quem barra de verdade é o banco. */
export const can = (user: CurrentUser, code: string) =>
  user.permissions.includes(code);

/** Sessão expirada, ou troca de senha pendente, levam direto à tela certa. */
export function redirectIfNeeded(error: ApiError, next = "/terminais"): void {
  if (error.code === "FA402") {
    redirect(`/login?next=${encodeURIComponent(next)}&expired=1`);
  }
  if (error.code === "FA403") {
    redirect("/trocar-senha");
  }
}

/** Usuário da sessão. A API confere no banco a cada requisição, por isso não há cache. */
export async function requireUser(next?: string): Promise<CurrentUser> {
  const result = await apiFetch<CurrentUser>("/auth/me");
  if (!result.ok) {
    redirectIfNeeded(result.error, next);
    throw new Error(result.error.message);
  }
  if (result.data.mustChangePassword) {
    redirect("/trocar-senha");
  }
  return result.data;
}
