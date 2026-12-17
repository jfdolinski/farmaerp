import type { Metadata } from "next";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser } from "@/lib/api";
import { Shell } from "../app-header";
import { ErrorNotice } from "../error-notice";
import styles from "../terminais/page.module.css";
import type { LabelImage, LabelTemplate } from "./label";
import { Templates } from "./templates";

export const metadata: Metadata = { title: "Etiquetas · Suri" };

interface LabelData {
  can_manage: boolean;
  templates: LabelTemplate[];
  images: LabelImage[];
}

/** Etiquetas: os modelos do grupo e o editor. A emissão (puxar produtos e imprimir) vem na etapa seguinte. */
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
      <LabelsData />
    </Shell>
  );
}

async function LabelsData() {
  const result = await apiFetch<LabelData>("/admin/label-templates");
  if (!result.ok) redirectIfNeeded(result.error, "/etiquetas");
  return (
    <>
      <div className={styles.header}>
        <h1>Etiquetas</h1>
      </div>
      <p className={styles.hint}>
        Monte aqui os modelos de etiqueta: o tamanho da folha, quantas etiquetas cabem nela e o que vai em cada uma (textos, campos do
        produto e do desconto, imagens e código de barras).
      </p>
      <section className={styles.card}>
        {result.ok ? (
          <Templates templates={result.data.templates} images={result.data.images} canManage={result.data.can_manage} />
        ) : (
          <ErrorNotice error={result.error} />
        )}
      </section>
    </>
  );
}
