// Aba Medicamento: quando aparece e o que mostra. Só consulta: tudo vem do Catálogo.

type Details = Record<string, string | boolean | { code: string | null; name: string | null }> | null;

export interface MedicineData {
  active_ingredient: string | null;
  ms_registration: string | null;
  controlled_class: string | null;
  catalog_details: Details;
}

/** Medicamento: o que o Catálogo marca assim ou, sem a marca, o que tem registro, lista de controle ou dado de medicamento. */
export function isMedicine(product: MedicineData): boolean {
  const details = product.catalog_details ?? {};
  if (typeof details.is_medicine === "boolean") return details.is_medicine;
  return (
    [product.active_ingredient, product.ms_registration, product.controlled_class].some(Boolean) ||
    Object.keys(details).some((field) => field.startsWith("med_"))
  );
}

/** Tipo de receita pela lista de controle: a mesma regra do caixa (app.prescription_type_for). */
export function prescriptionText(controlledClass: string | null): string {
  if (!controlledClass) return "Sem receita controlada";
  if (["A1", "A2", "A3"].includes(controlledClass)) return "Notificação de Receita A (amarela)";
  if (controlledClass === "B1") return "Notificação de Receita B (azul)";
  if (controlledClass === "B2") return "Notificação de Receita B2 (azul)";
  if (controlledClass === "C2") return "Notificação de Receita Especial de retinoides";
  if (controlledClass === "C3") return "Notificação de Receita de talidomida";
  if (controlledClass === "antimicrobial") return "Receita de antimicrobiano, em duas vias";
  return "Receita de Controle Especial, em duas vias";
}

/** As linhas da aba, na ordem da tela; o que o Catálogo não tem aparece como não informado. */
export function medicineRows(product: MedicineData): [string, string][] {
  const detail = (field: string) => {
    const value = product.catalog_details?.[field];
    return typeof value === "string" ? value : null;
  };
  const missing = "Não informado pelo Catálogo";
  const list = product.controlled_class;
  return [
    ["Registro no MS", product.ms_registration ?? missing],
    ["DCB", detail("med_dcb") ?? missing],
    ["Princípio ativo", product.active_ingredient ?? missing],
    ["Lista de controle", list === "antimicrobial" ? "Antimicrobiano" : (list ?? "Não controlado")],
    ["Tipo de receita", prescriptionText(list)],
    ["Tarja", detail("med_stripe") ?? missing],
    ["Tipo de medicamento", detail("med_type") ?? missing],
    ["Forma farmacêutica", detail("med_form") ?? missing],
    ["Apresentação", detail("med_presentation") ?? missing],
    ["Classe terapêutica", detail("med_therapeutic_class") ?? missing],
    ...(detail("med_notes") ? [["Observações", detail("med_notes")!] as [string, string]] : []),
  ];
}
