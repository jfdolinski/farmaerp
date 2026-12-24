/** Nome e explicação de cada rotina automática da plataforma (o banco guarda só o código). */
export const ROUTINES: Record<string, { name: string; about: string }> = {
  catalog_products: { name: "Catálogo: lista de produtos", about: "Atualiza os produtos vinculados com estoque e vincula os sem Catálogo." },
  catalog_images: { name: "Catálogo: imagens", about: "Traz as imagens dos produtos vinculados." },
  catalog_fiscal_tables: { name: "Catálogo: tabelas de NCM e NBS", about: "Baixa as tabelas fiscais e reaplica a tributação." },
  customer_abc: { name: "Curva ABC", about: "Recalcula as curvas de clientes e de produtos que venceram." },
  pdv_habits: { name: "Hábitos do PDV", about: "Ordem das formas de pagamento de cada pessoa no caixa." },
  scheduled_expenses: { name: "Despesas programadas", about: "Gera as despesas do mês que ainda faltam." },
  support_files: { name: "Limpeza dos anexos do suporte", about: "Tira os anexos com mais de 10 dias." },
  signup_purge: { name: "Limpeza dos cadastros da tela de entrada", about: "Apaga os dados de quem se cadastrou há mais de 90 dias." },
  whatsapp_notices: { name: "WhatsApp: avisos do crediário", about: "Põe na fila os avisos de vencimento e de atraso do dia." },
  sales_goals: { name: "Metas automáticas", about: "Cria as metas do mês pelo crescimento padrão e refaz as automáticas até o dia 3." },
  weather: { name: "Clima das filiais", about: "Busca no INMET a chuva e a temperatura dos dias que faltam, para o painel: o histórico pelos pacotes anuais abertos e os dias recentes com o token." },
  accountant_xml: { name: "Envio de XML ao contador", about: "No dia configurado em cada empresa, prepara o envio dos XML do mês anterior ao contador." },
  accountant_mail: { name: "E-mail ao contador", about: "Envia ao contador os arquivos de XML prontos, um e-mail por parte." },
  xml_export: { name: "Exportação de XML", about: "Monta em segundo plano os arquivos de XML pedidos em Fiscal › Exportar XML." },
  catalog_requests: { name: "Catálogo: produtos pedidos", about: "Atualiza o produto de nota importada ou que voltou ao estoque." },
  sale_mail: { name: "E-mail de venda", about: "Envia a nota da venda ao cliente." },
  correction_mail: { name: "E-mail de carta de correção", about: "Envia o pedido de carta de correção ao fornecedor." },
  signup_mail: { name: "E-mail de cadastro", about: "Envia o link de finalizar o cadastro e o aviso de cadastro novo." },
  whatsapp: { name: "WhatsApp", about: "Envia a fila de mensagens das filiais no ritmo de cada número." },
  mail_inbox: { name: "Leitura do e-mail das filiais", about: "Lê as notas e os boletos que chegam por e-mail." },
  push: { name: "Notificações do celular", about: "Envia os avisos ao Suri Equipe." },
  tasks: { name: "Tarefas", about: "Gera as tarefas programadas." },
  imports: { name: "Importações", about: "Processa os arquivos de notas enviados." },
  nfce_resend: { name: "Reenvio de NFC-e em contingência", about: "Reenvia à Sefaz as notas emitidas sem conexão." },
  dfe: { name: "Notas da Sefaz (DF-e)", about: "Baixa as notas emitidas contra as filiais e envia as manifestações." },
  sngpc: { name: "SNGPC", about: "Envia as remessas e busca o resultado." },
  pbm: { name: "PBM", about: "Expira autorizações sem venda e conclui os estornos." },
  flow_orders: { name: "Flow: pedidos", about: "Busca os pedidos dos canais de venda." },
  flow_delivery: { name: "Flow: entregas", about: "Envia as entregas e os avisos ao Flow." },
  dashboard: { name: "Painel", about: "Recalcula os números do painel." },
  scheduled_prices: { name: "Preços agendados", about: "Aplica os preços de compra com data marcada." },
  purchase_content: { name: "Conteúdo das notas de compra", about: "Lê os itens das notas de compra recebidas." },
};

export const routineName = (code: string) => ROUTINES[code]?.name ?? code;

export type RunStatus = "running" | "ok" | "idle" | "failed";

export interface RoutineRow {
  code: string;
  kind: "daily" | "continuous";
  run_at: string | null;
  last_seen_at: string | null;
  last_run: { status: RunStatus; trigger: "schedule" | "manual"; started_at: string; finished_at: string | null; changed: number | null; message: string | null } | null;
  last_ok_at: string | null;
  runs_today: number;
  failed_today: number;
  done_today: boolean;
  late: boolean;
  silent: boolean;
  next_run_at: string | null;
}

export interface RunRow {
  id: string;
  code: string;
  kind: "daily" | "continuous";
  trigger: "schedule" | "manual";
  status: RunStatus;
  started_at: string;
  finished_at: string | null;
  read_count: number | null;
  changed_count: number | null;
  failed_count: number | null;
  error_code: string | null;
  message: string | null;
}

export const RUN_STATUS: Record<RunStatus, string> = {
  running: "Em andamento",
  ok: "Concluída",
  idle: "Nada a fazer",
  failed: "Falhou",
};

/** Rotina que este servidor nunca rodou (desligada, sem a configuração dela ou esperando a primeira rodada). */
export const routineOff = (row: RoutineRow) => row.last_seen_at === null;

/** Situação da rotina agora, em palavras, e se pede atenção. */
export function routineState(row: RoutineRow): { text: string; attention: boolean } {
  // Sem a chave, a API nem liga a rotina dos avisos: os celulares não recebem nada.
  if (routineOff(row) && row.code === "push") return { text: "Desligada: confira a chave do Firebase na API", attention: true };
  if (routineOff(row)) return { text: "Ainda não rodou neste servidor", attention: false };
  if (row.last_run?.status === "running") return { text: "Em andamento", attention: false };
  if (row.kind === "daily") {
    if (row.done_today) return { text: "Feita hoje", attention: false };
    if (row.late) return { text: row.failed_today > 0 ? "Atrasada: falhou hoje" : "Atrasada", attention: true };
    if (row.failed_today > 0) return { text: "Falhou hoje: vai tentar de novo", attention: true };
    return { text: "Aguardando a hora", attention: false };
  }
  if (row.silent) return { text: "Sem sinal há mais de 2 horas", attention: true };
  if (row.last_run?.status === "failed") return { text: "Última rodada falhou", attention: true };
  return { text: "Funcionando", attention: false };
}
