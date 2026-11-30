# Contrato FarmaERP ↔ Flow (versão 1)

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

A venda foi feita e paga no caixa; o operador marcou "Entrega". Só sobem vendas com entrega.

`POST /erp/v1/deliveries`

```json
{
  "id": "0195f3a0-0000-7000-8000-000000000001",
  "sale": {
    "code": "3-000042",
    "sold_at": "2026-11-29T14:03:00-03:00",
    "total": "57.80",
    "items": [
      { "description": "DIPIRONA 500MG C/10 COMP", "quantity": "2" },
      { "description": "SORO FISIOLOGICO 0,9% 500ML", "quantity": "1" }
    ]
  },
  "recipient": { "name": "Maria Exemplo", "phone": "41999990000" },
  "address": "Rua das Flores, 100, ap. 12 - Centro - Curitiba/PR",
  "note": "Interfone quebrado, ligar ao chegar",
  "paid": true,
  "amount_to_collect": "0.00"
}
```

- **Idempotência:** `id` é o identificador da entrega no FarmaERP. Se o mesmo `id` chegar de novo,
  o Flow devolve a entrega que já existe (200), sem duplicar.
- **Campos opcionais:** `recipient.name`, `recipient.phone` e `note` podem faltar.
- **O que não vai:** CPF e dados de pagamento.
- **Venda já paga:** por enquanto a venda do balcão sempre vai paga (`paid: true`,
  `amount_to_collect: "0.00"`). Os campos já existem para quando houver cobrança na entrega.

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

**Pagar na entrega:** na criação da entrega (seção 2), `paid` vem `false` e `amount_to_collect` traz o
total que o entregador recebe.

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
  "customer": { "name": "João Exemplo", "document": null, "phone": "41988880000", "email": null },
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
{ "event": "delivery.status", "delivery_id": "0195f3a0-0000-7000-8000-000000000001", "status": "out_for_delivery", "at": "2026-11-29T14:30:00-03:00" }
{ "event": "order.created", "order_id": "PED-9001" }
```

- **`delivery_id`:** o `id` que o FarmaERP enviou ao criar a entrega.
- **`status` de `delivery.status`:** `accepted`, `out_for_delivery`, `delivered`, `failed` ou
  `cancelled`.
- **`order.created`:** só um aviso. O FarmaERP busca o pedido pela rota 4.
