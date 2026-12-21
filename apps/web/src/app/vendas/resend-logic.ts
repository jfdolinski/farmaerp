// Vários pedidos de reenvio ao caixa de uma vez: o resumo do que voltou, sem a tela.

/** Vendas por pedido (o banco confere de novo). */
export const STORE_LIMIT = 200;

export interface SaleResendResult {
  id: string;
  code: string | null;
  /** Vazio: pedido feito. */
  error: { code: string; message: string } | null;
}

/** Não é falha: a nota já está autorizada (FA696) ou já há um pedido esperando o caixa (FA697). */
const NOT_NEEDED = new Set(["FA696", "FA697"]);

export function resendSummary(results: readonly SaleResendResult[]): { text: string; refused: SaleResendResult[] } {
  const refused = results.filter((r) => r.error !== null);
  const asked = results.length - refused.length;
  const idle = refused.filter((r) => NOT_NEEDED.has(r.error!.code)).length;
  const failed = refused.length - idle;
  const parts = [
    asked === 1 ? "1 pedido feito ao caixa" : `${asked} pedidos feitos ao caixa`,
    idle > 0 && (idle === 1 ? "1 não precisava" : `${idle} não precisavam`),
    failed > 0 && (failed === 1 ? "1 falhou" : `${failed} falharam`),
  ];
  return { text: `${parts.filter(Boolean).join(", ")}.`, refused };
}
