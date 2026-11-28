// Fora do "use client": a página de servidor e os componentes usam.

/** O código que a pessoa digita: o de vendas escolhido, senão o sequencial. */
export const userCode = (user: { code: string; sales_code: string | null }) => user.sales_code ?? user.code;
