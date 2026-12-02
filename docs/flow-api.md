# Contrato FarmaERP ↔ Flow (versão 3)

O FarmaERP define este contrato e o Flow o implementa. Tudo é HTTPS com JSON em UTF-8. Os exemplos
usam só dados fictícios.

## Configuração

- **Endereço:** a API do FarmaERP lê o endereço base do Flow da variável `FLOW_URL` (por exemplo,
  `https://flow.exemplo.com.br/api`). Sem ela, a ligação fica desligada.
- **Chave por filial:** cada filial do FarmaERP é uma loja no Flow, com a própria chave.
  - **Quem gera:** o Flow gera a chave, no formato `flw_` seguido de 16 a 200 caracteres
    `[A-Za-z0-9_-]`.
  - **Onde cadastra:** a chave é cadastrada na retaguarda do FarmaERP, que a guarda cifrada.
  - **Como vai:** a chave vai no cabeçalho `Authorization: Bearer flw_...`, nunca na URL.
  - **Conferência:** ao salvar a chave, o FarmaERP chama `GET /erp/v1/ping`.
- **Limites:** o FarmaERP não segue redirecionamentos e espera até 15 segundos por resposta.

## Respostas e erros

| Resposta do Flow | O que o FarmaERP faz |
| --- | --- |
| 2xx | Sucesso. |
| 401 ou 403 | Chave recusada: para de chamar o Flow com essa filial por 6 horas, até trocarem a chave. |
| 408, 429, 5xx, tempo esgotado ou falha de rede | Tenta de novo, esperando 1, 2, 5, 15 e 30 minutos e depois de hora em hora. Na 48ª tentativa, a entrega fica como recusada. |
| Outros 4xx | Recusa definitiva: a entrega fica como recusada e a retaguarda mostra o código. |

Corpo de erro esperado (opcional): `{ "code": "TEXTO_CURTO" }`. O FarmaERP guarda só o status HTTP
e esse `code` (até 40 caracteres de `[A-Z0-9_]`), nunca o corpo inteiro.

## 1. Conferir a chave

`GET /erp/v1/ping` → `200 { "store": "Loja Centro" }`

## 2. Entrega de venda do balcão (FarmaERP → Flow)

A venda foi feita no caixa e o operador marcou "Entrega". Só sobem vendas com entrega. A venda pode
estar paga na loja ou ficar para pagar na entrega.

`POST /erp/v1/deliveries`

```json
{
  "id": "0195f3a0-0000-7000-8000-000000000001",
  "sale": {
    "code": "3-000042",
    "sold_at": "2026-11-29T14:03:00-03:00",
    "total": "65.30",
    "items": [
      { "description": "DIPIRONA 500MG C/10 COMP", "quantity": "2" },
      { "description": "SORO FISIOLOGICO 0,9% 500ML", "quantity": "1" },
      { "description": "TAXA DE ENTREGA", "quantity": "1" }
    ]
  },
  "recipient": { "name": "Maria Exemplo", "phone": "41999990000" },
  "address": "Rua das Flores, 100, ap. 12 - Centro - Curitiba/PR",
  "reference": "Portão azul",
  "note": "Interfone quebrado, ligar ao chegar",
  "mode": "express",
  "fee": "7.50",
  "paid": false,
  "amount_to_collect": "65.30",
  "payment": {
    "on_delivery": true,
    "methods": [
      { "method": "cash", "amount": "35.30" },
      { "method": "credit_card", "amount": "30.00" }
    ],
    "change_for": "50.00",
    "change_out": "14.70"
  }
}
```

- **Idempotência:** `id` é o identificador da entrega no FarmaERP. Se o mesmo `id` chegar de novo,
  o Flow devolve a entrega que já existe (200), sem duplicar.
- **Campos opcionais:** `recipient.name`, `recipient.phone`, `reference`, `note`,
  `scheduled_for` e `payment.change_for` podem faltar.
- **`mode`:** `normal`, `express` ou `scheduled`. Agendada traz `scheduled_for` (data e hora).
- **`fee`:** taxa de entrega cobrada na venda (`"0.00"` sem taxa).
- **Pagamento:**
  - **Paga na loja:** `paid: true`, `amount_to_collect: "0.00"`, `payment.on_delivery: false` e
    `payment.methods` vazio.
  - **Pagar na entrega:** `paid: false` e `amount_to_collect` traz o total que o entregador recebe.
  - **`payment.methods`:** quanto o cliente combinou pagar em cada forma: `cash` (dinheiro),
    `credit_card`, `debit_card` ou `pix`.
  - **`payment.change_for`:** a nota com que o cliente vai pagar o dinheiro ("troco para").
  - **`payment.change_out`:** o troco que o entregador leva da loja.
  - **Para o entregador:** o Flow mostra o combinado em palavras, por exemplo: "O cliente vai pagar
    R$ 35,30 em dinheiro e R$ 30,00 no cartão de crédito. Leve R$ 14,70 de troco (troco para R$ 50,00)."
- **O que não vai:** CPF e dados de cartão.
- **Campos novos:** o Flow ignora campos que não conhece. O FarmaERP pode acrescentar campos sem
  mudar a versão.

Resposta: `200` ou `201` com `{ "id": "ENT-123" }`. O `id` da resposta é o número da entrega no Flow
(1 a 100 caracteres), que aparece na tela da venda.

## 3. Cancelamento (FarmaERP → Flow)

A venda foi cancelada depois de a entrega já estar no Flow.

`POST /erp/v1/deliveries/{id do Flow}/cancel` com `{ "reason": "sale_cancelled" }`

- **Resposta:** `200`. O Flow também responde `200` se a entrega já estiver cancelada.
- **Entrega já feita:** `409 { "code": "ALREADY_DELIVERED" }`. O FarmaERP mostra na venda que a
  entrega não pôde ser cancelada.

## 3a. Taxa de entrega (FarmaERP → Flow) — versão 2

O operador marca a venda como entrega e pede a taxa. O FarmaERP espera até 60 segundos; sem
resposta (ou com erro), o operador digita a taxa.

`POST /erp/v1/delivery-fee`

```json
{ "total": "57.80", "payment_type": "cash", "mode": "express", "address": "Rua das Flores, 100 - Centro - Curitiba/PR", "scheduled_for": null }
```

- **`total`:** valor da venda sem a taxa.
- **`payment_type`:** `cash` (à vista) ou `term` (a prazo).
- **`mode`:** `normal`, `express` ou `scheduled` (com `scheduled_for`, data e hora).

Resposta: `200 { "fee": "7.50" }`.

## 3b. Andamento no FarmaERP (FarmaERP → Flow) — versão 2

O FarmaERP avisa o Flow de dois momentos da venda:

- **`accepted`:** a nota da venda (NFC-e ou NF-e) foi autorizada. Pode sair para a entrega.
- **`finished`:** o caixa recebeu o retorno do entregador e baixou a entrega. Só acontece com
  pagamento na entrega.

`POST /erp/v1/deliveries/{id do Flow}/status`

```json
{ "status": "accepted", "at": "2026-11-29T14:05:00.000Z" }
```

- **`at`:** a hora da autorização da nota ou da baixa.
- **Resposta:** `200`. O Flow também responde `200` se o aviso repetir.
- **Novas tentativas:** sem resposta, o FarmaERP tenta de novo em 1, 5 e 15 minutos e depois de hora
  em hora, até 24 vezes. Outro `4xx` encerra o aviso.
- **Ordem:** `finished` pode chegar sem `accepted` quando a nota ainda não foi autorizada. Depois de
  `finished`, `accepted` não vem mais.

## 3c. Endereço corrigido (FarmaERP → Flow) — versão 3.2

Quando o Flow avisa que não achou o endereço no mapa (`delivery.problem` com `ADDRESS_NOT_FOUND`, seção
5), o caixa corrige e o FarmaERP manda:

`POST /erp/v1/deliveries/{id do Flow}/address`, com o cabeçalho `X-Store-Cnpj: <CNPJ da filial>`

```json
{ "address": "Avenida Fredolin Wolf, 1234, Pilarzinho, Curitiba, PR, 82115-000" }
```

- **Formato do endereço:** o mesmo da entrega e da taxa: `rua, número (ou S/N), bairro, cidade, UF,
  00000-000`, só com vírgulas. O complemento vai em `reference` na entrega.
- **Respostas:**
  - `200`: o Flow procura de novo no mapa;
  - `409 ALREADY_ASSIGNED`: a loja já chamou o entregador. O FarmaERP guarda o endereço e tira o aviso;
  - `409 CANCELLED`: a entrega foi cancelada ou ignorada;
  - `404 NOT_FOUND`: o id é de outra filial ou não existe;
  - `422 INVALID_ADDRESS`: o endereço tem menos de 5 ou mais de 300 caracteres.

## 4. Pedidos do Flow (Flow → FarmaERP) — 9F-3b

`GET /erp/v1/orders?status=pending` → `{ "orders": [ ... ] }`

Cada pedido vem no formato abaixo:

```json
{
  "id": "PED-9001",
  "status": "new",
  "fulfillment": "delivery",
  "delivery_address": "Rua Exemplo, 50 - Centro",
  "prepaid": false,
  "note": "Sem troco para 100",
  "customer": {
    "name": "Maria Exemplo",
    "document": "52998224725",
    "phone": "43999998888",
    "email": null,
    "code": "123",
    "found": true,
    "address": {
      "postal_code": "86160000",
      "street": "Rua A",
      "number": "50",
      "complement": null,
      "district": "Centro",
      "city": "Porecatu",
      "state": "PR"
    }
  },
  "items": [ { "barcode": "7890000000001", "product_code": null, "quantity": "1", "unit_price": "12.90" } ]
}
```

- **`fulfillment`:** `delivery` ou `pickup`.
- **`status`:** `new` cria o orçamento. `cancelled` cancela o orçamento, se ainda não foi vendido.
- **Confirmação:** depois de criar ou cancelar o orçamento, o FarmaERP confirma com
  `POST /erp/v1/orders/{id}/ack` e o corpo `{ "quote_code": "F000123", "result": "created" }`. O
  `result` pode ser `created`, `cancelled`, `already_sold` ou `rejected`. O Flow tira da lista de
  pendentes os pedidos confirmados.
- **Frequência:** o FarmaERP busca os pedidos a cada 2 minutos e na hora em que recebe o webhook
  `order.created`.
- **Cliente:** o orçamento é ligado ao cliente da loja pelo `document` (CPF ou CNPJ, único no grupo
  econômico).
  - `found` e `code` (resultado da busca da seção 4b) são só aviso. O documento decide sozinho,
    inclusive com `found: true` e `code` de outro cliente.
  - Sem cadastro com o documento, o cliente é cadastrado com `name` e `email`. Isso vale para
    `found` `false` e `null`. Sem `name`, nada é cadastrado e o orçamento fica sem cliente.
  - Cliente que já existe não tem o nome nem o e-mail alterados.
  - `phone` (10 ou 11 dígitos) e `address` entram nas listas de telefones e endereços do cliente.
    Não viram principal, e os principais da loja não mudam. O que já existe na lista não é repetido.
    Assim, um telefone ou endereço que o cliente trocou no Flow passa a constar no FarmaERP.
  - `address` precisa de `street`, `city` e `state`; o resto pode ser nulo. CEP inválido fica de
    fora. Endereço recusado (UF desconhecida, campo longo demais) também fica de fora, e o cliente e
    o pedido seguem. E-mail inválido não é gravado.
  - `document` nulo ou inválido: o orçamento fica sem cliente, só com o contato (`name` e `phone`).
  - Pedido repetido (o mesmo `id` antes do ack) não cria outro cliente. Pedido cancelado não cadastra
    nada.

## 4b. Cliente pelo CPF (Flow → FarmaERP)

O Flow consulta o cliente ao gravar cada pedido. Com o cadastro, o cliente confere ou troca o telefone
e o endereço no Flow.

`POST /integrations/flow/branches/{branchId}/customers/lookup`, assinado como o webhook (seção 5),
com o corpo `{ "document": "52998224725" }`.

- **`document`:** CPF só com dígitos (11). Fora disso: `422` com `{ "code": "FA005" }`.
- **Assinatura:** errada, fora da janela de 5 minutos, filial sem chave ou inexistente: `401` com
  `{ "code": "FA674" }`. JSON quebrado: `400` com `{ "code": "FA007" }`.
- **Achou** (cliente do grupo econômico da filial, não apagado):

  ```json
  {
    "customer": {
      "code": "123",
      "name": "Maria Exemplo",
      "email": "maria@exemplo.com",
      "phones": [ { "number": "43999998888", "label": "mobile", "whatsapp": true } ],
      "addresses": [
        {
          "label": "home", "postal_code": "86160000", "street": "Rua A", "number": "50",
          "complement": null, "district": "Centro", "city": "Porecatu", "state": "PR",
          "reference": "Portão azul"
        }
      ]
    }
  }
  ```

  - `code` é texto. `email` pode ser `null`, e as listas podem vir vazias.
  - Nenhum telefone ou endereço é marcado como principal.
  - `label` do telefone: `mobile`, `home`, `work` ou `other`. `label` do endereço: `home`,
    `work` ou `other`.
- **Não achou** (inexistente, apagado ou CPF com dígito verificador errado):
  `{ "customer": null }`.
- O CPF não é gravado no log. Erro ou demora na busca não impede o pedido, que desce com
  `found: null`.

## 4a. Separação do pedido (FarmaERP → Flow) — versão 3

A loja separa o pedido antes de vendê-lo. O FarmaERP avisa o Flow do andamento e manda as alterações
para o cliente aceitar no app. Os avisos de um mesmo pedido saem na ordem em que aconteceram: o
seguinte só vai depois de o anterior ter resposta.

### Andamento

`POST /erp/v1/orders/{id do pedido no Flow}/status`

```json
{ "status": "separating", "quote_code": "F000123", "at": "2026-12-01T14:05:00.000Z" }
{ "status": "ready", "quote_code": "F000123", "at": "2026-12-01T14:20:00.000Z" }
{ "status": "cancelled", "quote_code": "F000123", "reason": "Produto em falta", "at": "2026-12-01T14:21:00.000Z" }
{ "status": "invoiced", "quote_code": "F000123", "sale_code": "1-000045", "total": 25.8, "delivery_id": "0195f3a0-0000-7000-8000-0000000000d1", "at": "2026-12-01T14:30:00.000Z" }
```

- **`separating`:** alguém da loja começou a separar o pedido. O aviso sai uma vez só.
- **`ready`:** o pedido está separado e conferido. Isso acontece quando nada mudou ou quando o
  cliente aceitou a alteração.
- **`cancelled`:** a loja cancelou o pedido. O `reason` tem de 3 a 500 caracteres e pode ser
  mostrado ao cliente. Também vem quando a venda do pedido é cancelada na loja, com o motivo
  "Venda cancelada na loja" e o `sale_code`.
- **`invoiced` (versão 3.1):** a venda do pedido foi concluída no caixa. Ela leva o `sale_code` e o
  `total` da venda.
  - **Entrega:** o `delivery_id` é o id da entrega no FarmaERP. O Flow manda a situação dessa
    entrega pelo aviso `delivery.status` (seção 5) com esse id (atribuída a romaneio, saiu,
    entregue). Ela aparece na venda e no controle de entregas do caixa.
  - **Retirada:** o `delivery_id` vem nulo.
- **`at`:** a hora em que aconteceu na loja.

### Alteração para o cliente aceitar

Quando a loja muda produto ou quantidade, o pedido fica esperando o cliente.

`POST /erp/v1/orders/{id do pedido no Flow}/changes`

```json
{
  "change_id": "0195f3a0-0000-7000-8000-0000000000c1",
  "quote_code": "F000123",
  "original": [ { "barcode": "7890000000001", "product_code": 1, "name": "Produto Exemplo", "quantity": 2, "unit_price": 10, "discount": 0, "total": 20 } ],
  "proposed": [ { "barcode": "7890000000001", "product_code": 1, "name": "Produto Exemplo", "quantity": 1, "unit_price": 10, "discount": 0, "total": 10 } ],
  "total_before": 20,
  "total_after": 10,
  "at": "2026-12-01T14:15:00.000Z"
}
```

- **`change_id`:** o número da alteração. Pode haver mais de uma: se o cliente recusou, a loja manda
  outra. Só a última vale.
- **`original`:** o pedido como chegou. **`proposed`:** como ficou. Os itens trazem código de
  barras, código do produto, nome, quantidade, preço, desconto e total, com ponto decimal.
- **Pedido já pago** (`prepaid`): a loja só diminui quantidade ou tira item. O Flow devolve a
  diferença ao cliente.
- **Resposta do cliente:** vem pelo webhook (`order.change_answered`, seção 5).
  - **Aceitou:** o pedido fica pronto e o aviso `ready` vem em seguida.
  - **Recusou:** volta para a separação. A loja ajusta e manda outra alteração, ou cancela.

### Respostas

- **Resposta esperada:** `200`. O Flow também responde `200` se o aviso repetir.
- **Sem resposta, `404` ou `405`:** o FarmaERP tenta de novo em 1, 5 e 15 minutos e depois de
  hora em hora, até 24 vezes. Assim, o FarmaERP pode ir ao ar antes da rota existir no Flow.
- **Outro `4xx`:** encerra o aviso. Por exemplo, `{ "code": "ORDER_CLOSED" }` quando o pedido já
  foi fechado no Flow.

## 5. Webhook (Flow → FarmaERP) — 9F-3b

`POST {API do FarmaERP}/integrations/flow/branches/{id da filial no FarmaERP}/webhook`

- **Cabeçalhos:**
  - `X-Flow-Timestamp`: segundos Unix;
  - `X-Flow-Signature: sha256=<hex>`, que é o HMAC-SHA256 de `"{timestamp}.{corpo cru}"` com a chave
    da filial.
- **Validade:** o FarmaERP recusa assinatura errada e timestamp fora de 5 minutos.
- **Respostas:** `200 { "status": "ok" }` aceito; `200 { "status": "ignored" }` evento desconhecido ou
  entrega que não é da filial; `401` assinatura, horário ou filial que não confere (sempre a mesma
  resposta); `400` evento fora do formato. Só o `5xx` vale nova tentativa.

Eventos:

```json
{ "event": "delivery.status", "delivery_id": "0195f3a0-0000-7000-8000-000000000001", "status": "out_for_delivery", "at": "2026-11-29T14:30:00-03:00", "route": { "code": "R-12", "driver": "Carlos Exemplo" } }
{ "event": "order.created", "order_id": "PED-9001" }
{ "event": "order.change_answered", "order_id": "PED-9001", "change_id": "0195f3a0-0000-7000-8000-0000000000c1", "accepted": true }
```

- **`delivery_id`:** o `id` que o FarmaERP enviou ao criar a entrega.
- **`status` de `delivery.status`:** `assigned` (entrou num romaneio), `accepted`,
  `out_for_delivery`, `delivered`, `failed` ou `cancelled`. Avisos mais antigos que o último
  recebido são ignorados.
- **`route` (opcional, versão 2):** o romaneio da entrega: `code` (até 40 caracteres) e `driver`
  (nome do entregador, até 120). Os dois podem faltar. Um campo que não vem mantém o último recebido.
  O caixa e a venda mostram o romaneio e o entregador.
- **`order.created`:** só um aviso. O FarmaERP busca o pedido pela rota 4.
- **`delivery.problem` (versão 3.2):** a entrega parou antes de virar chamada.

  ```json
  { "event": "delivery.problem", "delivery_id": "<id da entrega no FarmaERP>", "flow_id": "FE-11", "at": "2026-12-01T23:14:00.000Z",
    "problem": { "code": "ADDRESS_NOT_FOUND", "fixed_in": "farmaerp", "message": "...", "fix": "...", "detail": null } }
  ```

  - **`code`:** de `A` a `Z`, `0` a `9` e `_`, até 40 caracteres.
  - **`fixed_in`:** `farmaerp` (o caixa corrige o endereço, seção 3c) ou `flow` (só o aviso). Sem
    `fixed_in`, `ADDRESS_NOT_FOUND` vale como `farmaerp` e os outros códigos como `flow`.
  - **`message`:** até 500 caracteres. **`fix`:** até 1.000. **`detail`:** até 300.
  - **`problem: null`:** a entrega voltou a andar e o aviso sai.
  - **Aviso antigo:** um aviso mais antigo que o último recebido é ignorado.
  - **Respostas:** `200 { "status": "ok" }` quando vale; `200 { "status": "ignored" }` quando a entrega
    não é da filial ou o `flow_id` não confere; `400` quando está fora do formato.
- **`order.change_answered` (versão 3):** a resposta do cliente à alteração (seção 4a).
  - **`accepted`:** `true` aceitou, `false` recusou.
  - **Respostas:** `200 { "status": "ok" }` quando vale; `200 { "status": "ignored" }` quando a
    alteração não é a última, o pedido já fechou ou não é da filial; `400` quando falta campo ou o
    formato está errado.

## 6. Produtos da filial (Flow → FarmaERP)

O Flow busca a lista de produtos de cada filial para montar a loja online e a venda pelo aplicativo.
Chama a cada atualização do catálogo (15 minutos por padrão, configurável por filial). A mesma rota
alimenta as etiquetas, os posts e as telas de preço; a lista do dia das etiquetas usa o filtro
`updated_since`.

`GET {API do FarmaERP}/integrations/flow/branches/{id da filial no FarmaERP}/products?limit=1000[&updated_since=...][&cursor=...]`

- **Endereço:** mesmo prefixo e mesmo endereço base do webhook (seção 5). Só HTTPS, sem
  redirecionamento.
- **Assinatura:** igual à do webhook, com o corpo vazio:
  - `X-Flow-Timestamp`: segundos Unix;
  - `X-Flow-Signature: sha256=<hex>`, que é o HMAC-SHA256 de `"{timestamp}."` (o timestamp seguido
    de um ponto) com a chave da filial.
- **Respostas de erro:**
  - `401`: assinatura que não confere, chave de outra filial, filial sem chave ou timestamp fora de
    5 minutos (sempre a mesma resposta);
  - `404`: filial inexistente;
  - `422 { "code": "FA005" }`: `limit`, `cursor` ou `updated_since` fora do formato.

Resposta `200`:

```json
{
  "products": [
    {
      "code": "1",
      "name": "Dipirona Exemplo 500 mg 20 comprimidos",
      "price": "12.90",
      "stock": "33",
      "barcode": "7890000000017",
      "list_price": "15.00",
      "unit": "UN",
      "category": "Medicamentos",
      "manufacturer": "Laboratório Exemplo",
      "active_ingredient": "Dipirona",
      "previous_price": "13.90",
      "updated_at": "2026-12-01T09:14:00.000Z"
    },
    { "code": "3", "name": "Soro Fisiológico 0,9% 500 ml", "price": "5.00", "stock": "0", "barcode": "7890000000055", "unit": "FR", "updated_at": "2026-10-20T13:02:41.517Z" }
  ],
  "next_cursor": "Mw"
}
```

- **Sempre vêm:**
  - `code`: código do produto no FarmaERP, o mesmo que o pedido do Flow manda em
    `items[].product_code` (seção 4);
  - `name`: nome do produto;
  - `price`: preço de venda da filial;
  - `stock`: estoque da filial (pode ser zero ou negativo; o Flow tira esses da loja);
  - `updated_at`: hora da última alteração que entra no filtro `updated_since` (abaixo), em UTC com
    milissegundos. Produto sem alteração desde o cadastro tem a hora do cadastro.
- **Opcionais (não vêm quando estão vazios):**
  - `barcode`: código de barras principal;
  - `list_price`: preço "de", o PMC da filial, só quando é maior que `price`;
  - `previous_price`: o preço da filial antes da última mudança de preço, para a etiqueta "de/por"
    (pode ser maior ou menor que `price`). Com `updated_since`, só vem quando essa mudança foi a
    partir da hora pedida;
  - `unit`: unidade (`UN`, `CX`, `FR`...);
  - `category`: o departamento do produto (1º nível da categoria);
  - `manufacturer`, `active_ingredient`: fabricante e princípio ativo.
- **Decimais:** texto com ponto, sem separador de milhar (`"12.90"`, `"2.5"`).
- **Quais produtos vêm:** os ativos na filial, com preço, sem o bloqueio de venda online do
  cadastro. Ficam fora os controlados (Portaria 344 e antimicrobianos), que não podem ser vendidos à
  distância, e o produto da taxa de entrega. Custo, margem e fornecedor nunca vêm.
- **Páginas:**
  - `limit`: de 1 a 1000 (sem ele, 1000);
  - ordem pelo `code`, estável entre as páginas;
  - `next_cursor`: texto opaco para pedir a página seguinte em `cursor`; `null` na última página.
    Cada página traz um cursor novo.
  - Com `updated_since`, todas as páginas repetem o mesmo valor; a paginação e a assinatura não mudam.
- **`updated_since` (opcional):** só os produtos alterados a partir dessa hora (inclusive). Sem ele,
  a filial inteira.
  - **Formato:** ISO 8601 com data, hora e fuso: `2026-12-01T03:00:00.000Z` ou
    `2026-12-01T00:00:00-03:00`. Segundos e fração (até 6 casas) são opcionais. O fuso vai até
    14 horas para mais ou para menos (`-14:00` a `+14:00`); na URL, o `+` vai codificado (`%2B`), senão chega como espaço. Data
    inexistente, sem fuso, fuso fora da faixa ou o parâmetro repetido: `422 { "code": "FA005" }`.
  - **O que conta como alteração:** mudança de fato, nesta filial, em `price`, no PMC que forma o
    `list_price`, em `name`, em `barcode` (código principal) ou em `unit`, a troca do item do
    Catálogo ligado ao produto (que pode mudar o PMC) e o produto cadastrado depois da hora.
  - **O que não conta:**
    - gravar o mesmo preço de novo;
    - mudar o preço da rede quando a filial tem preço próprio;
    - mudar o preço de outra filial;
    - mudar o PMC de outro estado;
    - estoque e os demais campos.
  - **Produto que voltou à loja:** o que volta à lista sem mudar esses campos (reativado na filial
    ou sem o bloqueio de venda online) não entra no filtro.
  - **Uso:** a lista do dia das etiquetas chama uma vez por ciclo com o início do dia no fuso da loja,
    por exemplo `updated_since=2026-12-01T03:00:00.000Z`.
