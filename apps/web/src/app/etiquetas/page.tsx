import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import type { LabelImage, LabelTemplate } from "./label";
import type { LabelPrint } from "./history";
import { Sections } from "./sections";

export const metadata: Metadata = { title: "Etiquetas · Suri" };

interface LabelData {
  can_manage: boolean;
  templates: LabelTemplate[];
  images: LabelImage[];
}

/** Etiquetas: emissão (puxar produtos, escolher o modelo e imprimir), os modelos do grupo e o histórico. */
export default function LabelsPage() {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando etiquetas...</p>}>
        <LabelsContent />
      </Suspense>
    </main>
  );
}

async function LabelsContent() {
  const user = await requireUser("/etiquetas");
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando etiquetas...</p>}>
      <LabelsData userId={user.userId} />
    </Shell>
  );
}

async function LabelsData({ userId }: { userId: string }) {
  const [result, branches, prints] = await Promise.all([
    apiFetch<LabelData>("/admin/label-templates"),
    apiFetch<{ id: string; name: string }[]>("/admin/label-branches"),
    apiFetch<LabelPrint[]>("/admin/label-prints"),
  ]);
  if (!result.ok) redirectIfNeeded(result.error, "/etiquetas");
  return (
    <>
      <div className={styles.header}>
        <h1>Etiquetas</h1>
      </div>
      <p className={styles.hint}>
        Puxe os produtos, escolha um modelo e imprima. Os modelos definem a folha, quantas etiquetas cabem nela e o que vai em cada uma
        (textos, campos do produto e do desconto, imagens e código de barras).
      </p>
      <section className={styles.card}>
        {result.ok ? (
          <Sections
            userId={userId}
            templates={result.data.templates}
            images={result.data.images}
            canManage={result.data.can_manage}
            // Quem só cuida dos modelos, sem consultar produtos, não emite nem vê o histórico.
            branches={branches.ok ? branches.data : []}
            prints={prints.ok ? prints.data : []}
          />
        ) : (
          <ErrorNotice error={result.error} />
        )}
      </section>
    </>
  );
}
