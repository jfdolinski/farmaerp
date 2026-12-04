import type { Metadata } from "next";
import Link from "next/link";
import QRCode from "qrcode";
import { Suspense } from "react";
import { apiFetch, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../app-header";
import { LinkPhone } from "./link";
import { siteOrigin } from "./origin";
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
          instalar, vincule o celular pelo código abaixo ou entre com o mesmo e-mail e senha da retaguarda.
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
            <h3>Vincular o meu celular</h3>
            <p className={styles.hint}>
              Com o app instalado, gere um código e leia com a câmera do celular: o app entra na sua conta sem digitar
              e-mail e senha. O código vale 5 minutos e uma vez só. Não mostre o código a outra pessoa: quem o usar
              entra como você.
            </p>
            <LinkPhone />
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
