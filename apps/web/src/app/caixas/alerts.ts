import { brl, PAYMENT_LABELS } from "../vendas/labels";
import { differenceText } from "./labels";

export interface CashAlert {
  kind: string;
  movement_id: string | null;
  detail: Record<string, unknown>;
}

/** O alerta do caixa em palavras, com os números que ele trouxe. */
export function alertText(alert: CashAlert): string {
  if (alert.kind === "closing_difference") {
    const order = ["cash", "credit_card", "debit_card", "pix"];
    const entries = Object.entries(alert.detail).sort(([a], [b]) => order.indexOf(a) - order.indexOf(b));
    const parts = entries.map(([method, value]) => {
      const text = differenceText(value as number);
      return `${PAYMENT_LABELS[method] ?? method}: ${text.charAt(0).toLowerCase()}${text.slice(1)}`;
    });
    return `Diferença no fechamento (${parts.join("; ")})`;
  }
  if (alert.kind === "return_payout") {
    const problems: Record<string, string> = {
      already_paid: "o documento já tinha sido pago",
      not_cash: "o documento não é de devolução em dinheiro",
      amount: "o valor é diferente do documento",
      other_branch: "o documento é de outra loja",
    };
    return `Sangria de devolução ${alert.detail.return_code}: ${problems[alert.detail.problem as string] ?? alert.detail.problem}`;
  }
  if (alert.kind === "credit_overpayment") {
    return alert.detail.return_code
      ? `Devolução ${alert.detail.return_code} abatida no crediário acima do que o cliente devia: ${brl(alert.detail.excess as number)} a devolver de outra forma`
      : `Recebimento do crediário de ${brl(alert.detail.amount as number)} acima do que o cliente devia: ${brl(alert.detail.excess as number)} a mais`;
  }
  if (alert.kind === "credit_receipt_release") {
    const actions: Record<string, string> = {
      "credit.waive_charges": "Multa e juros retirados",
      "credit.discount": "Desconto",
      "credit.rounding": "Arredondamento",
    };
    const reason = alert.detail.action === "credit.waive_charges" ? "sem a permissão" : "acima do limite de quem recebeu";
    return `${actions[alert.detail.action as string] ?? "Abatimento"} de ${brl(alert.detail.amount as number)} no recebimento do crediário ${reason}, sem liberação válida`;
  }
  if (alert.kind === "credit_receipt_balance") {
    return `Recebimento do crediário de ${brl(alert.detail.amount as number)}: o caixa cobrou sobre ${brl(alert.detail.expected as number)}, mas a conta já estava em ${brl(alert.detail.due as number)}`;
  }
  if (alert.kind === "withdrawal_above_limit") {
    const limit = alert.detail.operator_limit as number;
    return alert.detail.released_by
      ? `Sangria de ${brl(alert.detail.amount as number)} liberada por quem não tinha limite (${brl(alert.detail.releaser_limit as number)})`
      : `Sangria de ${brl(alert.detail.amount as number)} acima do limite do operador (${brl(limit)}), sem liberação`;
  }
  return alert.kind;
}
