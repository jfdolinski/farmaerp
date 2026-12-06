import type { Metadata } from "next";
import Link from "next/link";
import { Suspense } from "react";
import { apiFetch, redirectIfNeeded, requireUser, type CurrentUser } from "@/lib/api";
import { Shell } from "../../app-header";
import { ErrorNotice } from "../../error-notice";
import styles from "../../terminais/page.module.css";
import { dateTimeText } from "../../vendas/labels";
import { accuracyText, dayText, STATUS_LABELS } from "../labels";
import { CloseForm, type DetailItem, ReviewTable } from "../ui";

export const metadata: Metadata = { title: "Contagem por amostra · Suri" };

type Params = Promise<{ id: string }>;

interface Detail {
  id: string;
  name: string;
  branchName: string;
  assigneeName: string;
  dueOn: string;
  status: string;
  countedAt: string | null;
  closedAt: string | null;
  closedByName: string | null;
  canAdjust: boolean;
  items: DetailItem[];
}

export default function SampleCountPage({ params }: { params: Params }) {
  return (
    <main className={styles.page}>
      <Suspense fallback={<p className={styles.hint}>Carregando contagem...</p>}>
        <Content params={params} />
      </Suspense>
    </main>
  );
}

async function Content({ params }: { params: Params }) {
  const { id } = await params;
  const user = await requireUser(`/contagem/${id}`);
  return (
    <Shell user={user} loading={<p className={styles.hint}>Carregando contagem...</p>}>
      <Data id={id} user={user} />
    </Shell>
  );
}

async function Data({ id }: { id: string; user: CurrentUser }) {
  const result = await apiFetch<Detail>(`/admin/sample-counts/${encodeURIComponent(id)}`);
  if (!result.ok) {
    redirectIfNeeded(result.error, `/contagem/${id}`);
    return (
      <>
        <h1>Contagem por amostra</h1>
        <ErrorNotice error={result.error} />
        <p>
          <Link href="/contagem">Voltar para as contagens</Link>
        </p>
      </>
    );
  }
  const count = result.data;
  const counted = count.items.filter((item) => item.countedQuantity !== null);
  const matched = counted.filter((item) => item.difference === 0).length;
  const open = counted.filter((item) => item.difference !== 0 && item.resolution === null).length;
  const closed = count.status === "closed";

  return (
    <>
      <p>
        <Link href="/contagem">← Contagens</Link>
      </p>
      <h1>
        {count.name} · {dayText(count.dueOn)}
      </h1>
      <section className={styles.card}>
        <p>
          {count.branchName} · contada por {count.assigneeName} · <strong>{STATUS_LABELS[count.status] ?? count.status}</strong>
          {closed && count.closedAt && ` em ${dateTimeText(count.closedAt)} por ${count.closedByName ?? "—"}`}
        </p>
        <p>
          {counted.length} de {count.items.length} produtos contados · acuracidade{" "}
          <strong>{accuracyText(matched, counted.length)}</strong>
          {open > 0 && ` · ${open} diferença(s) sem resposta`}
        </p>
        {count.status === "open" && (
          <p className={styles.hint}>
            A contagem ainda está sendo feita no Suri Equipe. As diferenças dos itens já contados podem ser resolvidas desde já.
          </p>
        )}
      </section>
      <section className={styles.card}>
        <h2>Produtos</h2>
        <p className={styles.hint}>
          “Sistema” é o saldo da filial no instante em que o produto foi contado. As diferenças aparecem primeiro.
        </p>
        <ReviewTable id={count.id} items={count.items} closed={closed} canAdjust={count.canAdjust} />
      </section>
      {!closed && (
        <section className={styles.card}>
          <h2>Encerrar</h2>
          <p className={styles.hint}>
            Encerre depois de responder todas as diferenças. Produto que não foi contado fica de fora da acuracidade.
          </p>
          <CloseForm id={count.id} />
        </section>
      )}
    </>
  );
}
