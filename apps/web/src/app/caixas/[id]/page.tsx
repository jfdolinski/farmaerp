import { redirect } from "next/navigation";
import { Suspense } from "react";

type Params = Promise<{ id: string }>;

/** Endereço antigo do caixa: abre os detalhes no fechamento de caixa. */
export default function CashSessionPage({ params }: { params: Params }) {
  return (
    <Suspense fallback={null}>
      <ToClosing params={params} />
    </Suspense>
  );
}

async function ToClosing({ params }: { params: Params }): Promise<null> {
  redirect(`/caixas?caixa=${encodeURIComponent((await params).id)}&aba=detalhes`);
}
