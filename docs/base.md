# Suri – Passo a passo da base

Documento de estruturação da base do sistema. Stack: Flutter (PDV, multiplataforma inclusive Android), SQLite local enxuto, PostgreSQL central, NestJS (API) e Next.js (retaguarda web). Regras de negócio e conformidade ficam no banco (triggers, procedures, views). Usabilidade é a prioridade do projeto inteiro.

## Etapa 1 – Fundação

**Repositório**

- Monorepo com app Flutter, API NestJS, web Next.js e pasta dedicada ao banco (migrations, triggers, procedures e views versionadas).

**Identidade dos dados**

- UUID v7 como chave primária em todas as tabelas, gerado no próprio PDV (funciona offline, ordenado por tempo).
- Armazenamento binário: tipo uuid no Postgre, blob de 16 bytes no SQLite.
- Código humano curto para tela e cupom: produto e cliente com sequência única por grupo econômico; venda com número do terminal + contador do terminal (ex.: `2-000123`), gerado mesmo offline. Cliente criado offline fica sem código até sincronizar. O código nunca muda nem é reaproveitado e não substitui o número fiscal.
- Exclusão lógica (data de exclusão), nada é apagado fisicamente.
- Campos de auditoria e versão em toda tabela: criado em, atualizado em, versão, alterado por.

**Multifilial**

- Hierarquia: grupo econômico > empresa (CNPJ) > filial > terminal, com agrupamentos de filiais (regiões).
- Row Level Security liberando o conjunto de filiais que cada usuário pode ver.
- Relatórios por filial ou somados/consolidados, com subtotais por agrupamento.
- Views comuns para consultas do dia a dia; views materializadas com atualização agendada para relatórios pesados e consolidados. A API envia só resultados resumidos para economizar banda.

**Terminais**

- Primeira abertura: o app gera par de chaves no aparelho e exibe código curto ou QR code.
- Solicitação pela retaguarda ou pelo app do funcionário (leitura do QR), escolhendo a filial.
- Aprovação com nome do terminal e perfil (orçamento, caixa ou autoatendimento).
- Carga inicial do SQLite da filial antes de liberar vendas.
- Monitoramento: online/offline, último sync, pendências do outbox; bloqueio e revogação imediatos.
- Séries da NFC-e (65) e da NF-e (55) amarradas a cada terminal.

**Padrões**

- Logs estruturados com ID de rastreio do PDV até o banco; PDV guarda logs locais e envia no sync.
- Catálogo padronizado de códigos de erro: mensagem clara para o operador, detalhe técnico no log.
- Ambientes de desenvolvimento, homologação (Sefaz e Anvisa de teste) e produção.
- CI rodando testes do banco, triggers, procedures e sync antes de qualquer deploy.

## Etapa 2 – Núcleo de dados (Postgre)

### Produtos

- **Produto do Catálogo** (global, atualizado só pelo Catálogo): nome padrão, princípio ativo, fabricante, MS base, classificação de controlado, NCM, CEST, tributação por regime e estado, imagens, CMED.
- **Códigos de barras** em tabela própria, vários por produto, cada um com: principal (único, vai para etiqueta), envia para fornecedor, integra com marketplace/canais (tabela de canais extensível), ativo na leitura do PDV.
- **Produto da loja** (cadastro comercial único para toda a rede): nome de exibição, departamento > categoria > subcategoria, grupo de comissão, grupo de precificação, grupo de preço (família), flag PMC, bloqueio de venda online.
- **Preço** em tabela própria: padrão da rede com exceção por filial e histórico. Custo e estoque por filial.
- **PMC** por estado e região especial (área de livre comércio, Zona Franca), atualizado pela nota e pela CMED; se PMC da nota vier menor que o preço de venda, só avisa.
- **Status por filial** (grade no cadastro, uma linha por filial, com ação em massa):
  - Ativo: funciona normalmente.
  - Somente encomenda: ativo e vendável, fora do pedido de compra automático; sem estoque, avisa o vendedor que só sai por encomenda.
  - Bloqueado: vende o estoque restante, não entra em nenhum pedido; zerado, some da venda e da compra e só aparece na pesquisa do cadastro.
  - Inativo: igual ao bloqueado, mas não aparece nem na pesquisa do cadastro; filtro "mostrar inativos" para localizar e reativar com autenticação.
  - Toda mudança registra quem, quando e motivo.

**Fracionamento em três níveis** (o mais específico prevalece): produto, código de barras e relação produto-fornecedor.

**Entrada do XML – validação do item**

1. Busca o código do fornecedor da nota; achou, aplica o fracionamento da relação.
2. Busca pelo código de barras; achou, aplica o fracionamento do EAN e cria a relação com o fornecedor.
3. Relacionamento manual com produto existente; os novos códigos de fornecedor e de barras são adicionados sem apagar os existentes.
4. Item sem cadastro: primeira opção é duplicar cadastro; cadastro do zero consulta o Catálogo e preenche, com confirmação do usuário. Cadastro automático pelo Catálogo fica pronto, desligado por parâmetro.

- Segurança: custo líquido unitário (fracionado, com impostos e descontos) comparado ao custo médio; acima da tolerância, a linha trava até autenticação.

**Motor de regras de produto** (usado em tolerância, descontos, comissões, cashback, limites e demais regras). Hierarquia, do mais específico ao mais geral:

1. Produto
2. Grupo de preço (família)
3. Fabricante
4. Subcategoria
5. Categoria
6. Departamento
7. Grupo de precificação
8. Grupo de comissão
9. Padrão da loja

- Prioridade manual opcional para desempate.

### Estoque

- Movimentações imutáveis como fonte da verdade (nota, venda, devolução, transferência, ajuste, perda, inventário); correções por movimentação contrária.
- Saldo por produto, filial e lote, atualizado por triggers; total da rede por view.
- Lote e validade vindos da nota; baixa pelo vencimento mais próximo; lote obrigatório para controlados.
- MS por lote: o lote herda o MS base, ou recebe o MS do XML quando vier; divergência com o MS base gera aviso, com edição permitida e registro do valor original.
- PDV guarda só uma cópia de consulta do saldo.
- Venda offline com saldo local zerado: liberada só se o PDV estiver comprovadamente sem sincronizar há mais que o tempo mínimo (configurável por filial e por terminal), com aviso e autenticação do gerente; registro completo, relatório pós-sync e alerta de terminais com quedas frequentes.

### Clientes

- Cadastro único na rede, CPF obrigatório; sem CPF, venda como consumidor não identificado.
- CPF sem busca automática (LGPD). CNPJ com autopreenchimento por APIs gratuitas em cascata (BrasilAPI, ReceitaWS, CNPJá), aviso de CNPJ inativo/baixado; inscrição estadual via Sintegra ou digitada.
- Dependentes vinculados ao CPF do titular, com nome, grau de parentesco e data de nascimento (CPF opcional).
- Convênios com matrícula, limite e regras.
- Consentimento LGPD por finalidade (marketing, reconhecimento facial, cashback), revogável.
- Histórico de compras, uso contínuo, cashback e vale-crédito.

### Usuários e permissões

- Usuário único na rede, vinculado às filiais em que atua.
- Perfis com regras definidas e relacionados a várias pessoas (inclusive o perfil farmacêutico); uma pessoa pode ter vários perfis, com permissões somadas e prevalência do maior limite.
- Permissões granulares por ação, com limites de valor que também usam o motor de regras.
- Visibilidade de dados conforme filiais habilitadas e permissão de ver outros usuários.
- Liberação de supervisor registrando quem pediu, quem liberou e o motivo.

### Fiscal

- Tributação pelo Catálogo, separada por regime; a loja não edita.
- Por CNPJ: regime (a rede terá regimes diferentes), IE, certificado A1 criptografado, CSC.
- Numeração reservada no SQLite por terminal e série.
- Contingência offline com transmissão automática e alerta de prazo.

## Etapa 3 – SQLite enxuto e sincronização

- **No SQLite**: produtos ativos e por encomenda (bloqueados só enquanto houver saldo; inativos não descem), códigos de barras, preço da filial, tributação pronta, promoções e descontos vigentes, usuários e perfis da loja, cópia do estoque, configuração fiscal e outbox.
- **Clientes**: todos os clientes com débito no crediário, da rede inteira, descem para todos os terminais e ficam sempre sincronizados (pagamento em qualquer loja). Demais clientes são buscados online e gravados sob demanda.
- **Descida** incremental por versão, em pacotes compactados.
- **Subida** pelo outbox, na mesma transação local, em ordem; UUID garante que reenvio não duplica.
- **Conflitos**: o Postgre decide; casos ficam visíveis na retaguarda. Pagamento duplicado da mesma parcela em lojas offline vira crédito do cliente, com alerta.

## Etapa 4 – PDV e fluxo de venda

- Um único app com três modos por perfil de terminal: orçamento, caixa e autoatendimento; também instalável no Android para o vendedor.
- Abertura: autenticação e, no caixa, abertura de turno com fundo de troco.
- Montagem: identificação do cliente, busca por código de barras, nome, princípio ativo e fabricante, estoque de outras filiais, motor de descontos com explicação e avisos (controlado, encomenda, sem estoque).
- Controlados: dados da receita e do comprador, lote e liberação do farmacêutico. Com estoque negativo, a venda pode ser liberada com senha e sem dados SNGPC na hora, que são ajustados depois na tela de manutenção.
- Pagamento misto: dinheiro, PIX, cartão/TEF, crediário, cashback, convênio, vale-crédito.
- Margem mínima (parâmetro futuro, desligado): custo médio vs preço vendido, calculada sobre a venda inteira e sem considerar desconto de PBM; abaixo do mínimo, trava, com liberação do gerente conforme parâmetro.
- Finalização com escolha do modelo de nota: 65 imprime o cupom; 55 abre os campos obrigatórios (CPF/CNPJ, endereço, IE) puxando do cadastro, transmite à Sefaz e abre a DANFE A4. Comprovante por WhatsApp.
- Pós-venda: troca e devolução só na loja da compra (por questão fiscal), vinculadas à venda original; o cliente escolhe vale-crédito (válido só na loja da devolução), abatimento na fatura do convênio ou estorno no meio original.
- Orçamento com plaquinhas ou cupom, sangria em três níveis, fechamento com conferência cega (já definidos).

## Etapa 5 – Autenticação

- PIN, digital e rosto num serviço único; o método é definido por usuário (os três, só PIN, só câmera ou só biometria).
- Tela inicial com câmera reconhecendo e identificando sozinha; botão "entrar de outra forma" com código de usuário e o método configurado.
- Falha da câmera em usuário configurado para câmera: digita o código e o gerente libera, com registro.
- Reconhecimento facial com prova de vida, só o código numérico guardado (nunca a imagem), comparação local e offline.
- Cliente: o rosto identifica e o PIN confirma; só com consentimento LGPD.
- Códigos de funcionários descem para as filiais deles; os de clientes seguem o recorte de clientes.

## Etapa 6 – App do funcionário

- Sem vendas (vendas pelo PDV no Android).
- Liberações: notificação para os gerentes, aprovação com rosto ou digital, resposta imediata ao PDV; offline, a liberação é feita no terminal.
- Metas por filial, funcionário e período (faturamento, quantidade, produto, fabricante), em tempo real.
- Comissões pelo grupo de comissão e motor de regras, extrato venda a venda, devoluções descontadas.
- Comparecimento por geolocalização com raio por filial; não é ponto.
- Recebimento de notas: o recebedor lê o código de barras do DANFE de cada nota do entregador (várias em seguida) e informa os volumes; a central confere se a nota é da filial pelo XML ou pelo resumo da Sefaz (a chave traz o CNPJ do emitente, não o da loja), registra quem recebeu e busca sozinha a nota que ainda não tem. Ao ler a chave, o app mostra os volumes que a nota informa no frete do XML e, antes de o recebedor digitar, a soma das notas lidas; se o número digitado for diferente, avisa (sem impedir o registro). Nota cujo XML não traz os volumes, ou que o sistema ainda não tem, é avisada ao recebedor e fica fora da comparação. A retaguarda mostra o recebido ao lado do que as notas dizem.
- Conferência da entrada (check-in), na retaguarda: a contagem é cega (a quantidade da nota não aparece) e em unidades de estoque. Quem tem a permissão própria (`purchases.checkin_by_invoice`, que o Gerente recebe) pode conferir pela quantidade da nota, sem contar, depois de corrigir o fracionamento se precisar; a conferência e a auditoria registram que foi sem contagem. Conferência em grupo: de 2 a 30 notas do mesmo fornecedor e da mesma filial, escolhidas na lista da entrada ou pela leitura/digitação da chave de cada uma, numa contagem só, com o mesmo produto somado numa linha. O banco reparte o contado entre as notas na ordem do número; a falta ou a sobra fica na última nota do produto, que segue o fluxo normal (recontagem ou aceite da divergência). Não entram no grupo notas de fornecedores diferentes, com produto sem ligação, sem a confirmação exigida da Sefaz ou já conferidas.
- Contagem por amostra (acuracidade do estoque): a retaguarda agenda a contagem de uma filial (quem conta, data ou repetição) e as regras da amostra — sorteio por categoria ou subcategoria com quantidade, produtos com saldo e sem venda há N dias, produtos das vendas canceladas, de todas as devoluções e das notas de compra que precisaram do supervisor. A lista nasce no dia e aparece no Suri Equipe de quem conta, que lê o código de barras pela câmera, por leitor ou pelo teclado numérico (o campo não abre o teclado sozinho). A contagem é cega e não mexe no estoque: a retaguarda mostra o motivo de cada produto, o saldo na hora da contagem, o contado e a diferença; quem tem a permissão própria do ajuste pela contagem (separada do ajuste manual de estoque) ajusta com a senha, ou mantém o saldo. Produto controlado por lote é ajustado no Estoque, pelo lote.
- Curva ABC de produtos por filial: classifica cada produto (A, B, C, D ou sem curva) pela média mensal vendida = quantidade vendida no período ÷ dias úteis × 30. O período é da filial (padrão 120 dias) e termina sempre ontem; entram as vendas do PDV não canceladas e as importadas, menos as devoluções. Os dias úteis vêm do expediente da filial (cada dia da semana e os feriados valem 1, 0,5 ou 0; no feriado vale o menor) — feriados nacionais já contados, estaduais e municipais cadastrados por filial ou para o grupo. As faixas são da filial (padrão A 10, B 5, C 2, D 0,01), com exceção opcional por subcategoria. Cada curva tem o seu intervalo de recálculo (padrão 7, 5, 3 e 2 dias) na rotina de hora em hora, e toda mudança de curva fica no histórico. Configura quem tem `products.abc_manage` (o Gerente nasce com ela). A lista de produtos mostra a curva de cada filial que a pessoa vê e filtra por curva (ou sem curva). A curva da filial do terminal desce ao PDV com os dados do produto (só quando muda) e aparece na busca e nas informações do produto, para todo operador.
- Calculadora de estoque (retaguarda, em Produtos → Curva ABC → Calculadora), feita por fases. Fase 1, curva ABC: quem tem `products.abc_manage` refaz a conta da curva da filial com as vendas reais e parâmetros de teste (dias do período, data final até ontem, faixas e expediente) e vê os dias úteis com a conta, quantos produtos ficariam em cada curva (hoje e na simulação), a lista de produtos com a curva gravada, a simulada e quanto falta para subir, e a conta de cada produto por extenso. As exceções por subcategoria e os feriados cadastrados continuam valendo. A simulação usa as mesmas funções do banco que a curva de verdade e não grava nada; a lista mostra até 500 produtos, com busca e filtro "só os que mudam de curva".
- Calculadora de estoque, fase 2, média mensal (aba própria, mesma permissão): para cada produto vendido no período mostra três médias pela mesma conta de dias úteis da curva: a de hoje (tudo o que vendeu), a sem vendas atípicas e a sem atípicas e sem dias zerados. Venda atípica é a que passa do limite do produto: o padrão dele (a quantidade que 75% das vendas do período não passam) vezes a sensibilidade (padrão 3, de 2 a 50), nunca menos que o piso (padrão 10 unidades); só há corte com vendas bastantes no período (padrão 5). A venda atípica sai inteira, com o que foi devolvido dela. Dia zerado é o dia útil com saldo zerado ou negativo e nenhuma movimentação, contado só a partir da primeira entrada do produto na filial (antes disso o Suri não conhecia o estoque); esses dias saem dos dias úteis. A tela mostra a conta por extenso, as vendas tiradas e os períodos sem estoque. É só simulação: nada é gravado e a curva ABC de verdade continua usando a média de hoje, até a regra ser validada.
- Calculadora de estoque, fase 3, mínimo e máximo (aba própria, mesma permissão): mínimo = média limpa por dia × dias de mínimo da curva; máximo = média limpa por dia × dias de máximo. A média limpa é a da fase 2 sem atípicas e sem dias zerados, dividida por 30; a curva é a gravada do produto na filial; arredonda para cima, com venda o mínimo é pelo menos 1 e o máximo nunca fica abaixo do mínimo. Os dias de cobertura ficam gravados por subcategoria e curva (`stock_coverage_rule`), com dias de mínimo e de máximo para A, B, C e D: uma tabela para a rede e exceção por filial, que vence a da rede; sem herança de departamento ou categoria. Padrão sugerido para preencher as subcategorias vazias: A 5/10, B 8/15, C 10/20, D 18/35. Produto sem curva gravada ou em subcategoria sem dias não tem mínimo e máximo. Os dias da rede são de quem configura a curva em todas as filiais; a exceção, de quem configura na filial. A tela mostra por produto a média, os dias, o mínimo, o máximo, o estoque de agora e a situação (abaixo do mínimo, dentro, acima do máximo), com a conta por extenso.
- Estoque mínimo e máximo gravados (fase 4): cada produto tem, por filial, o mínimo e o máximo que valem e os da última conta (`product_stock_level`), com histórico das mudanças (`product_stock_level_event`: gravado, rotina, travado, destravado). A gravação usa os parâmetros oficiais da filial, não os de teste da calculadora: período e expediente da curva ABC, dias de cobertura e o corte das vendas atípicas guardado por filial (`stock_minmax_setting`: sensibilidade, piso e vendas mínimas). Na aba da fase 3, "Conferir o que muda" mostra quantos produtos ganham, sobem, descem ou ficam sem mínimo e máximo antes de "Gravar mínimo e máximo". A primeira gravação liga a rotina da filial: a partir daí, cada recálculo da curva ABC (rotina de hora em hora ou "Recalcular agora") refaz o mínimo e o máximo; a rotina pode ser desligada. Trava manual por produto e filial, no cadastro do produto (aba Estoque): com valores fixados à mão, a conta não altera o que vale e a tela mostra ao lado o que a conta daria; destravar volta à conta. Produto que deixa de ter conta (sem venda no período, sem curva ou sem dias na subcategoria) fica sem mínimo e máximo, sem apagar o registro. Grava e trava quem configura a curva ABC na filial. O mínimo e o máximo aparecem na calculadora (coluna Gravado), no cadastro do produto e na lista por curva, com o estoque de agora. Ainda não são enviados ao PDV.
- Sugestão de compra (fase 5; Compras › Sugestão de compra; permissão `purchases.suggest`, dada por padrão ao Gerente e a quem já lançava notas): entra o produto com mínimo e máximo gravados cujo estoque disponível (estoque de agora + mercadoria a caminho) está no mínimo ou abaixo dele; a quantidade é o que falta para o máximo, arredondada para cima em embalagem fechada (fracionamento do fornecedor, do código de barras ou do produto). Mercadoria a caminho são os itens de notas de compra da filial ainda em conferência, emitidas nos últimos 30 dias. O fornecedor é o da última compra lançada do produto na filial, com o último custo; produto nunca comprado aparece em "Sem fornecedor". Produto travado à mão entra com os valores travados; produto inativo, bloqueado ou sob encomenda na filial fica fora. A tela agrupa por fornecedor, mostra a conta por extenso, o valor estimado pelo último custo e a sobra do produto em outras filiais (acima do máximo gravado nelas), para transferir em vez de comprar. A pessoa ajusta a quantidade ou tira produtos e exporta a planilha (CSV) de tudo ou por fornecedor; nada é gravado. Ficam para depois: prazo de entrega e dias de pedido por fornecedor e a transferência entre filiais pela própria tela.
- Pedido de compra gravado (fase 6; Compras › Pedidos de compra; permissão `purchases.order`, dada por padrão ao Gerente e a quem já lançava notas; quem só vê a sugestão consulta os pedidos): nasce da sugestão de compra (um pedido por fornecedor, com as quantidades conferidas) ou à mão, escolhendo o fornecedor e incluindo produtos. Número sequencial por filial. Situações: rascunho (pode ser alterado), enviado, atendido em parte, atendido, encerrado (com saldo em aberto) e cancelado (só sem nenhuma baixa); enviado por engano volta para rascunho. O envio ao fornecedor é por fora (planilha CSV ou impressão) e a pessoa marca o pedido como enviado. Baixa: ao lançar a nota de compra, um trigger abate os pedidos enviados do mesmo fornecedor e filial, produto por produto, do mais antigo para o mais novo; o que vem a mais ou sem pedido não mexe em pedido nenhum; estorno ou cancelamento da nota desfaz a baixa. O saldo fica aberto até alguém encerrar. Mercadoria a caminho na sugestão passa a ser, por fornecedor, o maior entre o saldo dos pedidos enviados e as notas em conferência dos últimos 30 dias (a nota em conferência é a entrega do pedido, não soma em dobro); rascunho não conta, só é avisado na tela. Ficam para depois: envio do pedido por e-mail pelo sistema, vínculo manual da nota com o pedido e conferência do pedido na tela da nota.
- Anotação de compra e encomenda de cliente (Compras › Anotações e encomendas; permissão `purchases.request`, dada por padrão a Gerente, Farmacêutico, Operador de caixa e Balconista; lançadas pela retaguarda e pelo PDV): a anotação é o produto que alguém da loja percebeu que precisa ter, com recado opcional; a encomenda tem cliente do cadastro e quantidade. Na sugestão de compra as duas ficam em destaque (selo no produto, contagem no resumo, filtro e o recado na conta por extenso). A encomenda soma na quantidade a comprar e faz o produto entrar mesmo acima do mínimo, sem mínimo e máximo gravados ou fora de linha na filial; a anotação só destaca, e o produto só anotado vem num bloco próprio para o comprador incluir se quiser. Situações: aguardando compra; pedido feito (trigger: o produto entrou num pedido de compra enviado; pedido que volta para rascunho, é cancelado ou encerrado devolve para aguardando compra); chegou (trigger: nota de compra do produto lançada na filial; estorno ou cancelamento da nota volta atrás); entregue ao cliente (só encomenda, marcada pela loja); dispensada, com motivo (quem faz pedidos de compra, ou quem lançou). Quem lança encomenda busca o cliente por uma consulta própria (ao menos 3 caracteres, só nome e documento mascarado), sem precisar ver o cadastro de clientes. O nome do cliente só aparece para quem vê clientes ou lança encomendas e não vai para a planilha do fornecedor, que leva só a observação "Encomenda de cliente". Ficam para depois: lançamento pelo app da equipe, aviso automático ao cliente e reserva do estoque da encomenda quando a mercadoria chega.
- Anotação e encomenda pelo PDV (botão Anotar, Ctrl+N, na venda e no orçamento, inclusive com venda em andamento; com um produto destacado na busca ou pelas informações do produto, a janela abre com ele já escolhido): quem está no caixa e tem `purchases.request` lança a anotação (produto e recado opcional) ou a encomenda (produto, quantidade e o cliente identificado na venda; sem cliente, a própria janela chama a identificação do F4). O lançamento nasce com UUID no terminal e sobe pela outbox (`purchase_request`, aplicado por `app.sync_apply_purchase_request` com as mesmas regras da retaguarda, a pessoa e o terminal de origem em `purchase_request.terminal_id`), então funciona sem internet e não duplica; a janela mostra o que ainda aguarda envio. Lançamento recusado pela central (produto que deixou de existir, pessoa sem a permissão) vira conflito no monitor de sincronização. Com internet, a mesma janela lista as pendentes da filial (aguardando compra, pedido feito, encomenda que chegou), com o nome do cliente e sem telefone nem documento, e marca a encomenda como entregue ao cliente. Dispensar continua só na retaguarda.
- Atalho do PDV para a retaguarda (botão Retaguarda, Ctrl+W, na venda e no orçamento, inclusive com venda em andamento; só com internet): o terminal pede à central um endereço de uso único para quem está no caixa (o operador na venda, o vendedor no orçamento) e o abre no navegador do computador, já na conta da pessoa, na tela inicial, sem e-mail e senha. O código vale 1 minuto e uma vez só, vai no fragmento do endereço (não chega a log de servidor nem fica no histórico do navegador) e a central guarda só o resumo dele (`web_access_link`, com o terminal de origem; eventos `web_link_created` e `web_link_login` na auditoria de acessos). Só sai para quem trabalha na filial do terminal, está ativo, não está bloqueado e tem senha da retaguarda; terminal bloqueado ou revogado perde o atalho na hora. A sessão aberta é a comum do login (12 horas), e a troca de senha obrigatória continua valendo. O endereço da retaguarda vem da `WEB_URL` da API. A central confia no terminal quanto a quem está no caixa (PIN, digital ou rosto são conferidos no PDV).
- Despesas (Financeiro › Despesas e Financeiro › Tipos de despesa; permissões `expenses.view`, `expenses.manage` e `expenses.configure`, dadas por padrão ao Gerente): a despesa tem tipo (lista inicial que o grupo muda: aluguel, energia, água...), fornecedor do cadastro, mês de competência, valor e uma ou mais parcelas. Cada parcela vira um título no contas a pagar da filial que paga, com a mesma baixa e o mesmo estorno dos títulos das notas de compra (`payables.pay`); o título a pagar tem uma origem só, a nota ou a despesa. O custo pode ser rateado entre as filiais do grupo por percentual (soma 100; a última filial fica com a sobra do arredondamento); sem rateio fica todo na filial que paga, e os resumos do mês por tipo e por filial usam o rateio (view `v_expense_cost`). A despesa pode nascer paga (data e forma; exige `payables.pay`; não mexe no caixa do PDV, a sangria continua separada). Cancelar só sem parcela paga e com motivo: os títulos saem do contas a pagar e a despesa fica guardada como cancelada. O banco confere no fim da transação que o rateio e as parcelas fecham o valor da despesa.
- Despesas programadas (Financeiro › Despesas programadas; permissão `expenses.configure` na filial que paga): cada tipo pode ter uma ou mais programações, com a filial que paga, o fornecedor, o dia do vencimento (em mês mais curto vale o último dia), o valor, o rateio e a vigência em meses (de tal mês até tal mês, ou sem fim). A rotina da API (`ExpenseScheduleService`, de hora em hora; `EXPENSE_WORKER=off` desliga) chama `app.generate_scheduled_expenses`, que gera a despesa do mês corrente e a do seguinte quando o vencimento está a até 35 dias, uma vez só por programação e mês (a despesa cancelada não é gerada de novo; programação ou tipo desativado não gera). Valor fixo nasce pronto; valor variável nasce como estimativa, com a marca "valor a confirmar", e quem lança despesas confirma ou ajusta o valor e o vencimento (`app.confirm_expense_amount`): só despesa programada, ativa, de uma parcela e sem baixa; a despesa e o rateio mudam, o título antigo sai do contas a pagar e entra o novo, e fica no histórico.
- Impostos das despesas e créditos tributários (Financeiro › Créditos tributários; permissão `expenses.view` ou `expenses.manage`): cada despesa pode ter PIS, COFINS, ICMS, IBS e CBS (base, alíquota, valor e se gera crédito) e as retenções ISS, IRRF, INSS e CSRF, que nunca geram crédito e são só informativas (o título segue o valor lançado). Um imposto de cada por despesa (`expense_tax`), informado no lançamento ou depois (`app.set_expense_taxes`, fica no histórico), com a origem: digitado ou lido do XML da nota. O valor do imposto não passa do valor da despesa. A tela (`app.expense_tax_credits`) soma por mês de competência, filial que paga e imposto, separando o que gera crédito do que não gera, e lista as despesas de origem; despesa cancelada não entra.
- Faturas das despesas por e-mail (Financeiro › Faturas por e-mail): cada programação pode ter o e-mail de quem manda a fatura (`expense_schedule.sender_email`). A leitura usa a caixa de entrada da filial que paga, a mesma das notas de compra (`MailInboxService`, com a opção de buscar notas ligada); a mensagem de um remetente cadastrado não entra como nota de compra: vira uma fatura recebida (`expense_mail`), com até 10 anexos de até 10 MB guardados no banco (`expense_mail_file`: XML, PDF, imagem e compactado), que abrem na tela da despesa sem poder executar nada. O que é lido (`expense-invoice.ts`): XML de NF-e, NFS-e nacional, CT-e, NF3e (energia) e NFCom (comunicação), com valor, vencimento, número e impostos; e a linha digitável no texto do PDF: boleto (valor e vencimento) ou conta de consumo (só o valor). Havendo boleto, valem o valor e o vencimento dele (é o que se paga) e o XML dá o número e os impostos. A despesa da fatura é a das programações daquele remetente com vencimento mais perto do lido (até 20 dias; sem vencimento lido, a que vence de 10 dias antes a 45 dias depois da chegada); cabendo em mais de uma programação, ninguém escolhe. Despesa de um título e sem baixa: o valor e o vencimento mudam na hora, o título antigo sai e entra o novo, o rateio acompanha e os impostos do XML entram (mantendo o "gera crédito" já marcado); o que havia antes fica na fatura recebida. Despesa com baixa, parcelada ou cancelada nunca muda: fica o aviso de valor diferente. Sem despesa, ou sem nada lido, a fatura fica pendente até alguém vincular (`app.link_expense_mail`, mesma regra da chegada) ou conferir (`app.resolve_expense_mail`); permissão `expenses.manage` na filial. O remetente de um e-mail pode ser forjado e o XML não tem a assinatura conferida: por isso nada pago muda, tudo fica registrado e a tela avisa para conferir o anexo antes de pagar. Endereços, assuntos e nomes de anexo nunca vão para o log.
- Controle de tarefas (Tarefas › Minhas tarefas, Acompanhamento e Rotinas; entrega 1: banco, API e retaguarda). A rotina (`task_routine`) diz o título, os perfis e as filiais que recebem, a frequência (a cada N minutos, horas, dias, semanas, meses ou anos, com horário para começar, janela do dia para minuto e hora, dias da semana e validade; horário de Brasília), a tolerância para começar, o prazo para finalizar depois de iniciada, o checklist (itens de marcar, texto ou número, obrigatórios ou não), se observação, foto, vídeo ou áudio são obrigatórios, e os pontos. A API (`TasksService`, a cada 20 segundos, `app.generate_tasks`) cria uma tarefa (`task`) por filial em cada ocorrência, com a cópia do que a rotina pedia naquele momento: mudar a rotina não mexe nas tarefas que já nasceram. Rotina com menos de 1 hora entre uma e outra não gera a próxima enquanto a anterior daquela filial não foi iniciada (não acumula); ocorrências perdidas com a API parada não são recriadas. Vê a tarefa quem tem um dos perfis da rotina na filial; quem inicia (`app.start_task`) fica responsável e só ele preenche (`app.save_task`), anexa e finaliza (`app.finish_task`, que exige os obrigatórios). Situações: pendente, em andamento, finalizada, cancelada e atrasada, que é calculada (ninguém iniciou dentro da tolerância, ou passou o prazo depois de iniciada) e continua até a tarefa ser feita ou o gerente cancelar com motivo (`app.cancel_task`); a finalizada fora do prazo fica marcada (`finished_late`). O percentual é o que foi preenchido (itens do checklist e os obrigatórios de observação e anexos) sobre o total. Anexos (`task_file`): foto até 10 MB, áudio até 20 MB, vídeo até 100 MB, até 10 por tarefa, guardados em pasta da API (subpasta `tasks` do volume do suporte, `task-files.ts`), sem prazo para apagar; abrem só para quem pode ver a tarefa, sem poder executar nada. Permissões: `tasks.configure` (rotinas) e `tasks.review` (acompanhar e cancelar), as duas já no Gerente; executar não pede permissão. Avaliação e pontos (entrega 2, `0236_task_rating`): quem tem `tasks.review` na filial dá de 1 a 5 estrelas, com comentário opcional, à tarefa finalizada por outra pessoa (`app.rate_task`; ninguém avalia a própria tarefa) e pode corrigir a nota. Pontos da tarefa finalizada (`app.task_score`): pontos da rotina × (no prazo 100%, com atraso 50%) × (nota ÷ 5); sem avaliação conta com nota cheia; a não finalizada não pontua. O ranking (Tarefas › Ranking, `app.task_ranking`) soma por pessoa no mês da finalização (horário de Brasília), por filial, com finalizadas, no prazo, com atraso e nota média, para quem tem `tasks.review`; cada pessoa vê em Minhas tarefas os seus pontos do mês, a nota e o comentário. Suri Equipe (entrega 3, `apps/staff_app/lib/tasks.dart`): o atalho Tarefas do app usa os mesmos endereços da retaguarda (`/tasks/...`) para listar, iniciar, preencher, guardar e finalizar; os anexos saem da câmera (foto e vídeo de até 2 minutos), da galeria ou do microfone (áudio de até 10 minutos), conferidos no celular antes do envio; sair da tarefa sem guardar guarda o que foi digitado; a tela mostra os pontos do mês, a nota e o comentário do gerente. Aviso de nova tarefa (`0237_task_push`): ao nascer a tarefa, o gatilho `task_push` põe na fila um aviso do tipo `task` para quem tem um dos perfis na filial e aparelho com aviso ligado; o texto é fixo ("Nova tarefa para você."), nunca leva o conteúdo, e o aviso que sobrou depois de alguém iniciar a tarefa é dispensado sem enviar; tocar no aviso abre as Tarefas. Ranking para a equipe (`0247_task_ranking_team`): `app.task_ranking` passa a atender qualquer pessoa, nas filiais que ela acessa; a equipe recebe só posição, nome, tarefas finalizadas e pontos, e os atrasos, as notas e as pendências de avaliação continuam só com quem acompanha as tarefas (`tasks.review`) em todas as filiais do recorte; o endereço é `/tasks/ranking`, usado pela retaguarda (Tarefas › Ranking, no menu de todos) e pelo Suri Equipe ("Ver o ranking da equipe", com troca de mês e a própria linha destacada).
- Escala da equipe (Escala › Turnos e regras; entrega 1: cadastros, `0248_schedule_settings`). Cada filial grava (`schedule_setting`, `app.save_schedule_setting`) o horário da loja por dia da semana, o piso por perfil (mínimo de pessoas de cada perfil por faixa de horário), a sobre-escala (minutos que quem rende chega antes de o outro sair, padrão 5), o mínimo de domingos de folga no mês (padrão 1) e a tolerância das horas da semana. Os turnos (`schedule_shift`, `app.save_schedule_shift`) são por perfil, com período (manhã, tarde ou noite), início, fim e intervalo de almoço ou descanso com horário sugerido; o intervalo não conta como hora trabalhada, o turno não vira o dia e o perfil não muda depois de criado; turno fora de uso é desativado, nunca apagado. Na pessoa (`schedule_person`, `app.set_schedule_person`) ficam a carga semanal e o turno preferido, que é só indicação. `app.schedule_config` devolve tudo de uma filial para a tela (sem filial, a primeira que a pessoa administra). Permissão `schedule.manage`, já no Gerente; a carga e a preferência de cada pessoa só aparecem para ela mesma e para quem administra a escala. Próximas entregas: grade por mês e semana com conferências (cobertura, almoço sem cobertura, sobre-escala, horas da semana, domingo de folga), meta de cupons para dimensionar caixa e balcão, e publicação com "Minha escala" no Suri Equipe.
- Chat de suporte: quem tem a permissão `support.chat` (nenhum perfil recebe sozinho) conversa com o suporte pelo Suri Equipe por texto, emoji, foto, vídeo e áudio gravado no app; cada pessoa tem uma conversa. Só os administradores da plataforma atendem, pela tela Suporte da Plataforma, em fila: a conversa aguarda (a mais antiga primeiro), um atendente a pega, responde, devolve à fila ou encerra; mensagem nova numa conversa encerrada a reabre na fila. Fica registrado quem abriu, pegou, devolveu e encerrou. As mensagens são imutáveis e mostram enviada, entregue e lida. Os anexos ficam em disco na API (imagem e áudio até 10 MB, áudio de até 5 minutos, vídeo até 50 MB) por 10 dias; depois a mensagem mostra "anexo expirado". O conteúdo das mensagens nunca vai para o log.
- Chamadas do suporte: com a conversa em atendimento, a pessoa (Suri Equipe) e o atendente (Plataforma) ligam um para o outro por áudio ou vídeo, de um para um e uma chamada por vez em cada conversa. Toca por 45 segundos; sem resposta, fica como não atendida. O som e a imagem vão direto de um aparelho para o outro (WebRTC), com um servidor de apoio na VPS para as redes que não deixam a ligação direta, e não são gravados. A central guarda só a situação da chamada e passa os recados de conexão entre os dois lados, apagados no fim e nunca escritos no log. A chamada termina quando alguém desliga, quando um lado some por 30 segundos ou quando a conversa sai do atendente, e vira uma linha na conversa (atendida com a duração, não atendida ou recusada). A chamada do suporte avisa o celular com o app fechado por notificação comum; tocar na notificação abre o app para atender.
- Aviso com o app fechado (Suri Equipe): mensagem nova do suporte avisa a pessoa da conversa; pedido de liberação do PDV avisa quem pode responder naquela filial (menos quem pediu). O aviso aparece na barra do celular com texto fixo ("Nova mensagem do suporte.", "Novo pedido de liberação aguardando a sua resposta."), nunca com o conteúdo, e ao tocar o app abre na tela certa. O aparelho registra o endereço de aviso preso à sessão: saiu, a sessão venceu ou outra pessoa entrou no aparelho, ele deixa de receber. Os avisos nascem no banco, por gatilho, numa fila; a rotina da API os entrega ao Firebase Cloud Messaging, tenta de novo quando falha (até 5 vezes) e tira de uso o endereço que o serviço recusa. Na hora do envio o banco confere de novo: pessoa ativa, com a permissão, mensagem ainda não lida, pedido ainda aguardando. Vários avisos seguidos do mesmo tipo viram um só. Sem a chave do Firebase configurada, os avisos ficam desligados e o resto funciona igual.
- Visibilidade conforme permissões e filiais habilitadas.

## Etapa 7 – Financeiro do cliente

- **Crediário**: conta titular e dependentes, venda > parcelas, recebimentos parciais e todas as formas de pagamento, juros, multa e atraso; limite sugerido pelo sistema e ajustado manualmente com registro.
- **Cashback**: meio de pagamento, gerado só sobre o valor pago; o valor pago com cashback não gera cashback novo; carência, validade, limite e extrato.
- **Descontos**: dez tipos no motor de regras, cada regra acumulável ou exclusiva; entre exclusivas, vale a de maior desconto, respeitando margem mínima e PMC.

## Etapa 8 – Fiscal e regulatório

- **Notas**: 65 e 55 emitidas pelo PDV, mesmo motor fiscal.
- **Carta de correção**: quando lote ou MS forem alterados na entrada, a nota fica com pendência; o sistema monta a solicitação ao fornecedor (único que pode emitir a CC-e), consulta os eventos das notas destinadas na Sefaz, vincula a CC-e ao receber e avisa para cobrar se demorar. Confirmar a obrigação com a contabilidade.
- **SNGPC** (API nova da Anvisa):
  - Tela de manutenção como entreposto: toda movimentação de controlado (entradas, saídas, vendas, transferências) fica pendente até o farmacêutico conferir, autenticar e definir a data de envio. Nada automático; avisos de prazo.
  - Sem confirmação e data, a movimentação não entra no XML.
  - Transmissão em ordem cronológica; pendência segura as movimentações posteriores do produto.
  - No XML, entradas antes das saídas.
  - Simulação de saldo por lote antes de confirmar; bloqueio com motivo quando a saída fica antes da entrada do lote ou o saldo fica negativo; correção guiada sugerindo data de saída igual ou posterior à entrada.
  - Cada movimentação usa o MS do seu lote.
- **PBMs**: conector por programa e fluxo único no PDV (identifica, consulta elegibilidade, aplica, confirma); desconto exclusivo e fora da margem mínima.

## Etapa 9 – Canais externos

- **WhatsApp**: um número por filial; conversas pelo WhatsApp Web dentro do PDV; envios em massa pela API oficial; SMS como canal secundário.
- **App de pedidos**: link para o cliente, login com CPF, pedido direto no sistema, bloqueio de controlados/receita pelo cadastro. Escolha da filial: primeiro a loja de saída da região, depois o estoque nas lojas mais próximas. Pedido incompleto: parametrizável por loja, com opção de solicitar transferência às lojas que têm estoque e entregar tudo junto; prazo informado por WhatsApp.
- **App do entregador**: entregadores compartilhados pela rede, despacho pelo mais próximo da loja de envio, aceite com valor e pontos A/B, rastreio por link no WhatsApp. Valor: taxa base mais valor por km, com faixas pelo valor da compra (desconto/grátis), e o entregador sempre recebe. Pagamento na entrega por maquininha e PIX pelo app, com controle do valor em posse do entregador.

## Distribuição e atualização automática

- Instalador desktop simples (Windows "avançar e concluir"; Linux pacote único).
- Serviço de atualizações na VPS, arquivos assinados; PDV baixa em segundo plano e aplica só em momento seguro (fechamento de caixa ou próxima abertura), com migração do SQLite e retorno à versão anterior em caso de falha.
- Liberação gradual pela retaguarda e visão da versão de cada terminal.
- Apps de celular pela Play Store com atualização dentro do app e versão mínima obrigatória.
- Suri Equipe (APK fora da loja): ao abrir, o app consulta a versão liberada na Plataforma, baixa o arquivo em segundo plano, confere o tamanho e o resumo SHA-256 do arquivo e oferece instalar; o Android sempre pede a confirmação da pessoa. Abaixo da versão mínima, a atualização é obrigatória.
- Sessão do Suri Equipe: a entrada feita no app (e-mail e senha ou vínculo por Minha conta, lendo o QR Code pela câmera do próprio app ou digitando o código) vale 30 dias sem uso e se renova a cada uso; cai se a pessoa for desativada, trocar a senha ou encerrar a sessão. As liberações continuam pedindo digital, rosto ou senha.

## Pendências

- Compras: prazo de entrega e dias de pedido por fornecedor, envio do pedido de compra por e-mail e transferência entre filiais pela sugestão, em conversa separada.
- Cadastro automático pelo Catálogo, quando ele estiver maduro.
- Ambiente Android (Android Studio) para os apps de celular.
