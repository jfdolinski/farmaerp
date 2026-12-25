import { redirect } from "next/navigation";

/** Endereço antigo do caixa: abre os detalhes no fechamento de caixa. */
export default async function CashSessionPage({ params }: { params: Promise<{ id: string }> }) {
  redirect(`/caixas?caixa=${encodeURIComponent((await params).id)}&aba=detalhes`);
}
