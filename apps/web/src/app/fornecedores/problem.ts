/** Pessoa física (CPF) ou jurídica (CNPJ). */
export type PersonType = "individual" | "company";

export interface FieldProblem {
  field: string;
  message: string;
  action: string;
}

interface SupplierData {
  legalName: string;
  stateRegistration: string;
  phone: string;
  email: string;
  postalCode: string;
  cityCode: string;
  state: string;
}

const digits = (value: string) => value.replace(/\D/g, "");

/** O número digitado é do outro tipo? O dígito verificador quem confere é o banco. */
export function documentProblem(personType: PersonType, document: string): FieldProblem | null {
  const clean = document.replace(/[^0-9A-Za-z]/g, "");
  if (personType === "individual" && !/^\d{11}$/.test(clean)) {
    return { field: "cnpj", message: "O CPF deve ter 11 números.", action: "Confira o CPF. Se for uma empresa, escolha Pessoa jurídica." };
  }
  if (personType === "company" && clean.length !== 14) {
    return { field: "cnpj", message: "O CNPJ deve ter 14 caracteres.", action: "Confira o CNPJ. Se for um CPF, escolha Pessoa física." };
  }
  return null;
}

/**
 * Qual campo fez o banco recusar o fornecedor (FA924). A regra é a do banco: isto só roda depois da
 * recusa, para a mensagem apontar o campo. Sem achar, devolve nulo e fica a mensagem geral.
 */
export function supplierProblem(data: SupplierData): FieldProblem | null {
  if (data.legalName.trim() === "") {
    return { field: "legalName", message: "Falta o nome do fornecedor.", action: "Informe o nome e salve de novo." };
  }
  const phone = digits(data.phone);
  if (phone !== "" && !/^\d{10,11}$/.test(phone)) {
    return { field: "phone", message: "O telefone é inválido.", action: "Informe o DDD e o número, com 10 ou 11 números, ou deixe vazio." };
  }
  if (data.email !== "" && !/^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(data.email)) {
    return { field: "email", message: "O e-mail é inválido.", action: "Confira o e-mail, como nome@empresa.com.br, ou deixe vazio." };
  }
  const postalCode = digits(data.postalCode);
  if (postalCode !== "" && postalCode.length !== 8) {
    return { field: "postalCode", message: "O CEP é inválido.", action: "Informe os 8 números do CEP ou deixe vazio." };
  }
  const cityCode = digits(data.cityCode);
  if (cityCode !== "" && cityCode.length !== 7) {
    return { field: "cityCode", message: "O código IBGE da cidade é inválido.", action: "Digite o CEP para ele se preencher sozinho ou deixe vazio." };
  }
  if (data.stateRegistration !== "") {
    if (data.state === "") {
      return { field: "state", message: "Falta o estado da inscrição estadual.", action: "Escolha o estado no endereço ou deixe a inscrição vazia." };
    }
    return {
      field: "stateRegistration",
      message: `A inscrição estadual não é válida para o estado ${data.state}.`,
      action: "Informe o número da inscrição, escreva ISENTO ou deixe vazio.",
    };
  }
  return null;
}
