import type { Metadata } from "next";
import { headers } from "next/headers";
import Link from "next/link";
import QRCode from "qrcode";
import { Suspense } from "react";
import { apiFetch, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import styles from "../terminais/page.module.css";

export const metadata: Metadata = { title: "Minha conta · Suri" };

interface AppVersion {
  version: string;
  size: number;
}

const sizeText = (bytes: number) => `${(bytes / 1024 / 1024).toLocaleString("pt-BR", { maximumFractionDigits: 1 })} MB`;

export default function AccountPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando a sua conta...</p>}>
        <AccountContent />
      </Suspense>
    </main>
  );
}

async function AccountContent() {
  const user = await requireUser("/minha-conta");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando a sua conta...</p>}>
      <AccountData user={user} />
    </Shell>
  );
}

/** Endereço pelo qual a pessoa abriu a retaguarda: é por ele que o celular vai baixar o app. */
async function siteOrigin(): Promise<string | null> {
  const list = await headers();
  const host = (list.get("x-forwarded-host") ?? list.get("host"))?.split(",")[0].trim();
  if (!host || !/^[A-Za-z0-9.-]+(:\d{1,5})?$/.test(host)) return null;
  const forwarded = list.get("x-forwarded-proto")?.split(",")[0].trim();
  const local = /^(localhost|127\.0\.0\.1)(:|$)/.test(host);
  const protocol = forwarded === "http" || forwarded === "https" ? forwarded : local ? "http" : "https";
  return `${protocol}://${host}`;
}

async function AccountData({ user }: { user: CurrentUser }) {
  const [version, origin] = await Promise.all([apiFetch<AppVersion>("/app-equipe/versao"), siteOrigin()]);
  const downloadUrl = origin ? `${origin}/app-equipe` : null;
  const qr = version.ok && downloadUrl ? await QRCode.toDataURL(downloadUrl, { margin: 1, width: 220, errorCorrectionLevel: "M" }) : null;

  return (
    <>
      <h1>Minha conta</h1>
      <section className={styles.card}>
        <h2>Meus dados</h2>
        <div className={styles.tableWrap}>
          <table>
            <tbody>
              <tr>
                <th scope="row">Nome</th>
                <td>{user.name}</td>
              </tr>
              <tr>
                <th scope="row">E-mail</th>
                <td>{user.email ?? "Não informado"}</td>
              </tr>
              <tr>
                <th scope="row">Código</th>
                <td>{user.code}</td>
              </tr>
            </tbody>
          </table>
        </div>
        <p>
          <Link href="/trocar-senha">Trocar a minha senha</Link>
        </p>
      </section>

      <section className={styles.card}>
        <h2>Suri Equipe no celular</h2>
        <p className={styles.hint}>
          O app do funcionário (Android): metas, comissões, pedidos de liberação do caixa e presença na filial. Depois de
          instalar, entre com o mesmo e-mail e senha da retaguarda.
        </p>
        {version.ok && qr && downloadUrl ? (
          <>
            <p>
              Aponte a câmera do celular para o código abaixo e baixe o app. Versão {version.data.version} ·{" "}
              {sizeText(version.data.size)}.
            </p>
            {/* eslint-disable-next-line @next/next/no-img-element -- imagem gerada na hora, sem arquivo para otimizar */}
            <img src={qr} width={220} height={220} alt="Código QR para baixar o Suri Equipe no celular" />
            <p className={styles.hint}>
              O Android pode perguntar se permite instalar apps deste navegador: aceite só para esta instalação. Se
              estiver no próprio celular, <a href="/app-equipe">baixe por aqui</a>.
            </p>
          </>
        ) : (
          <p className={styles.warning} role="status">
            {version.ok
              ? "Não foi possível montar o endereço do download. Abra a retaguarda pelo endereço normal e tente de novo."
              : `${version.error.message} ${version.error.action} (${version.error.code})`}
          </p>
        )}
      </section>
    </>
  );
}
