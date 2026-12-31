/**
 * Telas que pedem motivo. Cada campo de motivo (`ReasonInput`) usa um código daqui, e é daqui que sai a
 * lista de Motivos padrão. Tela nova com motivo: põe o código aqui e usa o campo; o teste
 * (places.test.mjs) falha se alguém escrever o campo de motivo por fora.
 */
export interface ReasonPlace {
  /** O que a pessoa está fazendo, como aparece no cadastro. */
  name: string;
  group: string;
  /** Tamanho aceito pelo banco (a Sefaz pede de 15 a 255). */
  min: number;
  max: number;
  /** Tela da Plataforma: usa o cadastro dela, não o do cliente. */
  platform?: boolean;
  /** O campo nunca vem preenchido sozinho. */
  noDefault?: boolean;
}

const place = (group: string, name: string, min = 1, max = 500, extra: Partial<ReasonPlace> = {}): ReasonPlace => ({ group, name, min, max, ...extra });

export const REASON_PLACES = {
  "nfce.cancel": place("Vendas e fiscal", "Cancelar NFC-e", 15, 255),
  "nfe.cancel": place("Vendas e fiscal", "Cancelar NF-e", 15, 255),
  "fiscal.void": place("Vendas e fiscal", "Inutilizar numeração", 15, 255),
  "sale.return": place("Caixa (PDV)", "Devolução"),
  "cash.withdrawal": place("Caixa (PDV)", "Sangria"),
  "cash.supply": place("Caixa (PDV)", "Suprimento"),
  "discount.release": place("Caixa (PDV)", "Liberar desconto"),
  "credit.release": place("Caixa (PDV)", "Liberar o crediário"),
  "controlled.pending": place("Caixa (PDV)", "Controlado sem saldo em lote"),
  "separation.cancel": place("Caixa (PDV)", "Cancelar pedido na separação", 3, 500),
  "release.deny": place("Vendas e fiscal", "Recusar pedido de liberação", 1, 500, { noDefault: true }),
  "discount.create": place("Vendas e fiscal", "Criar desconto", 1, 500, { noDefault: true }),
  "discount.promotions": place("Vendas e fiscal", "Promoções do produto", 1, 500, { noDefault: true }),
  "rule.edit": place("Vendas e fiscal", "Regras"),
  "sngpc.disregard": place("Vendas e fiscal", "Deixar fora do SNGPC"),
  "credit.open": place("Crediário e convênio", "Abrir crediário"),
  "credit.limit": place("Crediário e convênio", "Mudar o limite"),
  "credit.status": place("Crediário e convênio", "Bloquear ou liberar compras"),
  "credit.due_date": place("Crediário e convênio", "Mudar o vencimento"),
  "credit.renegotiate": place("Crediário e convênio", "Reparcelar"),
  "credit.debit": place("Crediário e convênio", "Lançar débito"),
  "agreement.invoice_cancel": place("Crediário e convênio", "Cancelar fatura do convênio"),
  "product.status": place("Produtos e estoque", "Mudar o status do produto"),
  "product.price": place("Produtos e estoque", "Mudar o preço", 1, 200),
  "product.sheet": place("Produtos e estoque", "Manutenção de produtos"),
  "stock.movement": place("Produtos e estoque", "Movimentar o estoque"),
  "stock.release": place("Produtos e estoque", "Liberação do supervisor no estoque"),
  "stock.batch": place("Produtos e estoque", "Alterar o lote"),
  "stock.reverse": place("Produtos e estoque", "Estornar movimentação"),
  "purchase.checkin_accept": place("Compras", "Aceitar divergência da conferência"),
  "purchase.cost_release": place("Compras", "Liberar o custo do item"),
  "purchase.fraction": place("Compras", "Alterar o fracionamento"),
  "purchase.imported_fraction": place("Compras", "Reprocessar notas importadas"),
  "purchase.remove": place("Compras", "Tirar a nota da tela"),
  "purchase.discard": place("Compras", "Descartar a nota"),
  "purchase.summary_dismiss": place("Compras", "Tirar da lista a nota aguardando ciência"),
  "purchase.reverse": place("Compras", "Estornar o lançamento da nota"),
  "purchase.cancel": place("Compras", "Cancelar a nota de compra"),
  "purchase.entry_delete": place("Compras", "Excluir a entrada"),
  "purchase.return": place("Compras", "Devolver ao fornecedor"),
  "purchase.correction_dismiss": place("Compras", "Dispensar a carta de correção", 5, 255),
  "request.dismiss": place("Compras", "Dispensar anotação ou encomenda", 1, 300),
  "payable.change": place("Financeiro", "Alterar o valor do título", 5, 300),
  "payable.delete": place("Financeiro", "Excluir títulos", 5, 300),
  "payable.reversal": place("Financeiro", "Estornar pagamento", 5, 300),
  "expense.cancel": place("Financeiro", "Cancelar despesa", 5, 300),
  "cash.informed": place("Financeiro", "Alterar o valor informado no caixa", 5, 300),
  "cash.reopen": place("Financeiro", "Reabrir a conferência do caixa", 5, 300),
  "onboarding.exempt": place("Administração", "Despesa que não se aplica à filial", 1, 200),
  "task.cancel": place("Administração", "Cancelar tarefa", 3, 500),
  "terminal.action": place("Administração", "Bloquear, liberar ou revogar terminal"),
  "whatsapp.optout": place("Administração", "Não enviar WhatsApp ao telefone", 1, 200),
  "platform.enter": place("Plataforma", "Entrar para alterar", 5, 200, { platform: true }),
} satisfies Record<string, ReasonPlace>;

export type ReasonPlaceCode = keyof typeof REASON_PLACES;

export const ALL_PLACES = "*";

const entries = Object.entries(REASON_PLACES) as [string, ReasonPlace][];

/** As telas de um cadastro (o do cliente ou o da Plataforma), agrupadas, na ordem de cima. */
export function placeGroups(platform: boolean): { group: string; places: { code: string; place: ReasonPlace }[] }[] {
  const groups: { group: string; places: { code: string; place: ReasonPlace }[] }[] = [];
  for (const [code, item] of entries) {
    if ((item.platform ?? false) !== platform) continue;
    let target = groups.find(({ group }) => group === item.group);
    if (!target) groups.push((target = { group: item.group, places: [] }));
    target.places.push({ code, place: item });
  }
  return groups;
}

/** Nomes das telas para a lista. Código que esta versão não conhece fica de fora. */
export const placeNames = (codes: string[]): string[] =>
  codes.includes(ALL_PLACES) ? ["Todas as telas"] : entries.filter(([code]) => codes.includes(code)).map(([, item]) => item.name);

export interface ReasonOption {
  reason: string;
  places: string[];
  default_places: string[];
}

/** Motivos que servem para a tela (pelo tamanho também) e o que já vem marcado nela. */
export function reasonsFor(options: ReasonOption[], code: string, item: ReasonPlace): { texts: string[]; preset: string } {
  const fits = options.filter(
    ({ reason, places }) =>
      (places.includes(ALL_PLACES) || places.includes(code)) && reason.length >= item.min && reason.length <= item.max,
  );
  return {
    texts: fits.map(({ reason }) => reason),
    preset: item.noDefault ? "" : (fits.find(({ default_places }) => default_places.includes(code))?.reason ?? ""),
  };
}

/** Telas escolhidas em que o texto não cabe: lá o motivo não aparece. */
export function misfits(text: string, codes: string[], platform: boolean): string[] {
  const length = text.trim().length;
  if (length === 0) return [];
  return entries
    .filter(([code, item]) => (item.platform ?? false) === platform && (codes.includes(ALL_PLACES) || codes.includes(code)))
    .filter(([, item]) => length < item.min || length > item.max)
    .map(([, item]) => (length < item.min ? `${item.name} (mínimo de ${item.min} letras)` : `${item.name} (máximo de ${item.max} letras)`));
}
