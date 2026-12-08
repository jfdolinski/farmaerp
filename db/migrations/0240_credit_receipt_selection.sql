-- Up Migration

-- Recebimento do crediário pelas parcelas escolhidas (pedido de 08/12, parte do banco).
--  * O PDV manda as parcelas que o operador marcou (installment_ids): o recebimento abate só nelas,
--    na ordem de sempre (multa e juros primeiro, depois as parcelas, da que vence antes para a que
--    vence depois). Sem a lista, abate em todas, como antes (PDV ainda não atualizado).
--  * Um recebimento pode ter várias formas: cada forma é um credit_payment com o mesmo receipt_id.
--  * Desce para o PDV, junto do crediário, o detalhe das vendas com parcela em aberto (produtos,
--    código, data e loja) e os números do cliente (tempo médio de pagamento, ticket médio e grupo).

ALTER TABLE credit_payment ADD COLUMN receipt_id uuid;
ALTER TABLE credit_payment ADD COLUMN installment_ids uuid[];
ALTER TABLE credit_payment ADD CONSTRAINT credit_payment_installment_ids_check
  CHECK (installment_ids IS NULL OR cardinality(installment_ids) BETWEEN 1 AND 500);
CREATE INDEX credit_payment_receipt_idx ON credit_payment (receipt_id) WHERE receipt_id IS NOT NULL;
DROP TRIGGER block_immutable_columns ON credit_payment;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_payment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'branch_id', 'terminal_id', 'cash_session_id', 'received_by', 'received_at',
    'method', 'amount', 'excess', 'card_brand', 'authorization_code', 'return_id', 'canceled_sale_id',
    'receipt_id', 'installment_ids', 'deleted_at'
  );
CREATE OR REPLACE VIEW v_credit_payment WITH (security_invoker = true) AS SELECT * FROM credit_payment WHERE deleted_at IS NULL;

-- Números do cliente para a tela de recebimento, nos últimos 12 meses:
--  * avg_payment_days: média de dias entre o vencimento e a quitação das parcelas pagas no caixa
--    (negativo = pagou antes). Parcelas abatidas por devolução ou cancelamento não contam.
--  * avg_ticket: valor médio das vendas que valem (as do PDV e as importadas), em todas as lojas.
CREATE FUNCTION app.credit_customer_stats(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH since AS (SELECT app.credit_today() - 365 AS day),
  paid AS (
    SELECT i.due_date, pg_catalog.max(al.received_on) AS paid_on
      FROM public.credit_installment i
      JOIN public.credit_account a ON a.id = i.account_id AND a.deleted_at IS NULL AND a.customer_id = p_customer_id
      JOIN public.credit_allocation al ON al.installment_id = i.id AND al.deleted_at IS NULL
      JOIN public.credit_payment cp ON cp.id = al.payment_id AND cp.deleted_at IS NULL
     WHERE i.deleted_at IS NULL
     GROUP BY i.id, i.due_date, i.amount
    HAVING pg_catalog.sum(al.principal) >= i.amount
       AND pg_catalog.bool_and(cp.method NOT IN ('return', 'cancel'))
  ),
  sales AS (
    SELECT s.total FROM public.sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
    UNION ALL
    SELECT s.total FROM public.imported_sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
  )
  SELECT pg_catalog.jsonb_build_object(
    'avg_payment_days', (SELECT pg_catalog.round(pg_catalog.avg(p.paid_on - p.due_date), 1)
                           FROM paid p, since WHERE p.paid_on > since.day),
    'paid_installments', (SELECT pg_catalog.count(*) FROM paid p, since WHERE p.paid_on > since.day),
    'avg_ticket', (SELECT pg_catalog.round(pg_catalog.avg(s.total), 2) FROM sales s),
    'sales_count', (SELECT pg_catalog.count(*) FROM sales),
    'customer_group_name', (SELECT g.name FROM public.customer c
                              JOIN public.customer_group g ON g.id = c.customer_group_id AND g.deleted_at IS NULL
                             WHERE c.id = p_customer_id)
  )
$$;

-- Vendas com parcela em aberto na conta, com os produtos: a tela de recebimento mostra cada parcela
-- por produto (o valor do produto rateado na parcela é conta do PDV, só para mostrar).
CREATE FUNCTION app.credit_open_sales(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'sale_id', s.id, 'code', s.code, 'sold_at', s.sold_at, 'branch_name', b.name,
           'installment_count', (SELECT pg_catalog.count(*) FROM public.credit_installment ci
                                  WHERE ci.sale_id = s.id AND ci.account_id = p_account_id AND ci.deleted_at IS NULL),
           'items', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'line', si.line, 'product_id', si.product_id, 'name', p.display_name,
                      'quantity', si.quantity, 'total', si.total) ORDER BY si.line)
               FROM public.sale_item si JOIN public.product p ON p.id = si.product_id
              WHERE si.sale_id = s.id AND si.deleted_at IS NULL), '[]'::jsonb)
         ) ORDER BY s.sold_at, s.id), '[]'::jsonb)
    FROM public.sale s
    JOIN public.branch b ON b.id = s.branch_id
   WHERE s.id IN (SELECT (st ->> 'sale_id')::uuid FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account_id)) st)
$$;

CREATE OR REPLACE FUNCTION app.pdv_customer_data(p_terminal_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN c.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'code', c.code, 'person_type', c.person_type, 'name', c.name, 'trade_name', c.trade_name,
           'document', c.document, 'birth_date', c.birth_date, 'phone', c.phone, 'email', c.email,
           'postal_code', c.postal_code, 'street', c.street, 'street_number', c.street_number,
           'complement', c.complement, 'district', c.district, 'city', c.city, 'city_code', c.city_code,
           'state', c.state,
           'state_registration', c.state_registration,
           'ie_indicator', app.customer_ie_indicator(c.ie_indicator, c.state_registration),
           'customer_group_id', c.customer_group_id,
           -- Endereços e telefones (o principal primeiro), para a entrega escolher sem internet.
           'addresses', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
                      'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
                      'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
               FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
           'phones', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
                      ORDER BY p.is_primary DESC, p.created_at, p.id)
               FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           'abc_curve', (
             SELECT a.curve FROM public.customer_abc a
              WHERE a.customer_id = c.id AND a.deleted_at IS NULL
                AND a.branch_id = (SELECT t.branch_id FROM public.terminal t WHERE t.id = p_terminal_id)
           ),
           'agreements', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'agreement_id', a.id, 'name', a.name, 'registration', ca.registration,
                      'credit_limit', ca.credit_limit, 'used', app.agreement_used(c.id, a.id)) ORDER BY a.name)
               FROM public.customer_agreement ca
               JOIN public.agreement a ON a.id = ca.agreement_id AND a.deleted_at IS NULL
              WHERE ca.customer_id = c.id AND ca.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Prescritores das receitas do cliente (o mais recente primeiro), sugeridos na próxima receita.
           'prescribers', COALESCE((
             SELECT pg_catalog.jsonb_agg(cp.health_professional_id ORDER BY cp.last_prescribed_at DESC, cp.health_professional_id)
               FROM public.customer_professional cp
               JOIN public.health_professional hp ON hp.id = cp.health_professional_id AND hp.deleted_at IS NULL AND hp.active
              WHERE cp.customer_id = c.id AND cp.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet;
           -- as vendas das parcelas (com os produtos) e os números do cliente, para a tela de recebimento.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states(a.id),
                      'sales', app.credit_open_sales(a.id),
                      'stats', app.credit_customer_stats(c.id),
                      'dependents', COALESCE((
                        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                 'id', d.id, 'name', d.name, 'relationship', d.relationship) ORDER BY d.name, d.id)
                          FROM public.customer_dependent d
                         WHERE d.customer_id = c.id AND d.credit_allowed AND d.deleted_at IS NULL
                      ), '[]'::jsonb))
               FROM public.credit_account a WHERE a.customer_id = c.id AND a.deleted_at IS NULL
           )
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.pdv_customer_cache cc
      ON cc.customer_id = ids.id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    LEFT JOIN public.customer c ON c.id = ids.id AND c.deleted_at IS NULL
     AND c.economic_group_id = (
       SELECT co.economic_group_id FROM public.terminal t
         JOIN public.branch b ON b.id = t.branch_id JOIN public.company co ON co.id = b.company_id
        WHERE t.id = p_terminal_id)
     AND (cc.id IS NOT NULL OR app.credit_has_debt(ids.id))
$$;

-- Recebimento de parcelas vindo do PDV. Abate na ordem do crediário (app.credit_allocate) com os
-- parâmetros da filial da conta, na data do recebimento, só nas parcelas marcadas (installment_ids)
-- quando o PDV manda a lista. Se o PDV recebeu mais que o devido nelas (outro caixa recebeu antes),
-- o dinheiro já entrou: fica o excesso no recebimento e o alerta do caixa.
CREATE OR REPLACE FUNCTION app.sync_apply_credit_payment(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  payment_id uuid;
  session_row public.cash_session;
  account public.credit_account;
  receiver uuid;
  amount numeric;
  received timestamptz;
  received_on date;
  selected uuid[];
  states jsonb;
  allocation jsonb;
  entry jsonb;
  due date;
BEGIN
  IF (p_payload ->> 'id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload ->> 'received_by') !~ uuid_any
     OR (p_payload ->> 'received_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR (p_payload ->> 'method') IS NULL OR (p_payload ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
     OR pg_catalog.jsonb_typeof(p_payload -> 'amount') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'amount')::numeric NOT BETWEEN 0.01 AND 9999999999.99
     OR (p_payload ->> 'amount')::numeric <> round((p_payload ->> 'amount')::numeric, 2)
     OR pg_catalog.length(p_payload ->> 'card_brand') > 30 OR pg_catalog.length(p_payload ->> 'authorization_code') > 30
     OR ((p_payload ->> 'receipt_id') IS NOT NULL AND (p_payload ->> 'receipt_id') !~ uuid_any)
     OR (pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') IS NOT NULL
         AND pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') <> 'null'
         AND (pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') <> 'array'
              OR pg_catalog.jsonb_array_length(p_payload -> 'installment_ids') NOT BETWEEN 1 AND 500
              OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_payload -> 'installment_ids') e
                          WHERE pg_catalog.jsonb_typeof(e.value) <> 'string' OR (e.value #>> '{}') !~ uuid_any))) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Recebimento do crediário fora do formato.';
  END IF;
  payment_id := (p_payload ->> 'id')::uuid;
  IF EXISTS (SELECT 1 FROM public.credit_payment p WHERE p.id = payment_id) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('credit_payment %s.', payment_id);
  END IF;
  session_row := app.terminal_open_session(p_terminal, (p_payload ->> 'cash_session_id')::uuid);
  receiver := (p_payload ->> 'received_by')::uuid;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = receiver AND u.economic_group_id = p_group_id) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Quem recebeu fora do grupo.';
  END IF;
  SELECT a.* INTO account FROM public.credit_account a
   WHERE a.customer_id = (p_payload ->> 'customer_id')::uuid AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Este cliente não tem crediário.'
      USING ERRCODE = 'FA834', DETAIL = 'Recebimento de cliente sem conta.';
  END IF;
  BEGIN
    received := (p_payload ->> 'received_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data do recebimento impossível.';
  END;
  received_on := (received AT TIME ZONE 'America/Sao_Paulo')::date;
  amount := (p_payload ->> 'amount')::numeric;
  IF pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') = 'array' THEN
    SELECT pg_catalog.array_agg(DISTINCT (e.value #>> '{}')::uuid) INTO selected
      FROM pg_catalog.jsonb_array_elements(p_payload -> 'installment_ids') e;
  END IF;
  -- Parcelas marcadas que não são da conta ou já foram quitadas ficam de fora: o que sobrar vira excesso.
  SELECT COALESCE(pg_catalog.jsonb_agg(s.value), '[]'::jsonb) INTO states
    FROM pg_catalog.jsonb_array_elements(app.credit_states(account.id)) s
   WHERE selected IS NULL OR (s.value ->> 'id')::uuid = ANY (selected);
  allocation := app.credit_allocate(states, amount, received_on, app.credit_policy_json(account.home_branch_id));

  INSERT INTO public.credit_payment (
    id, economic_group_id, account_id, branch_id, terminal_id, cash_session_id, received_by, received_at, method, amount,
    excess, card_brand, authorization_code, receipt_id, installment_ids
  ) VALUES (
    payment_id, p_group_id, account.id, session_row.branch_id, p_terminal.id, session_row.id, receiver, received,
    p_payload ->> 'method', amount, (allocation ->> 'excess')::numeric,
    NULLIF(pg_catalog.btrim(p_payload ->> 'card_brand'), ''), NULLIF(pg_catalog.btrim(p_payload ->> 'authorization_code'), ''),
    (p_payload ->> 'receipt_id')::uuid, selected
  );
  FOR entry IN SELECT value FROM pg_catalog.jsonb_array_elements(allocation -> 'allocations') LOOP
    SELECT i.due_date INTO due FROM public.credit_installment i WHERE i.id = (entry ->> 'id')::uuid;
    INSERT INTO public.credit_allocation (
      economic_group_id, payment_id, installment_id, received_on, fee, interest, principal, interest_open_after, accrued_on
    ) VALUES (
      p_group_id, payment_id, (entry ->> 'id')::uuid, received_on, (entry ->> 'fee')::numeric, (entry ->> 'interest')::numeric,
      (entry ->> 'principal')::numeric, (entry ->> 'interest_open_after')::numeric,
      CASE WHEN received_on > due THEN received_on END
    );
  END LOOP;
  IF (allocation ->> 'excess')::numeric > 0 THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, session_row.branch_id, session_row.id, 'credit_overpayment', pg_catalog.jsonb_build_object(
      'credit_payment_id', payment_id, 'amount', amount, 'excess', (allocation ->> 'excess')::numeric));
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION app.credit_customer_stats(uuid), app.credit_open_sales(uuid) FROM PUBLIC;
