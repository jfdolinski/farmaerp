-- Up Migration

-- D2 (controle de entregas): venda com entrega em todas as telas (caixa, autoatendimento e
-- orçamento), com a forma da entrega, a taxa e o pagamento combinado.
--   * Taxa de entrega: um produto do grupo escolhido na tela do Flow ("Taxa de entrega"). Ele entra
--     na venda como item, com o valor da taxa: não baixa estoque nem gera alerta de preço divergente.
--     O caixa recebe qual é o produto nos dados da filial.
--   * Pagar na entrega: a venda leva os pagamentos combinados (eles vão na NFC-e). A entrega marca
--     os de dinheiro, cartão e PIX como "a receber na entrega": eles saem do esperado do caixa até a
--     baixa (D3). O Flow recebe que a entrega não está paga e quanto cobrar.
--   * Forma da entrega: normal, expressa ou agendada (com data e hora); "troco para" no dinheiro.
--   * Orçamento: leva a entrega para o caixa (item de sincronização 'quote_delivery').

-- ===== Taxa de entrega =====

CREATE TABLE delivery_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  fee_product_id uuid REFERENCES product (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX delivery_setting_group_key ON delivery_setting (economic_group_id) WHERE deleted_at IS NULL;
CREATE INDEX delivery_setting_fee_product_idx ON delivery_setting (fee_product_id);
CALL app.apply_table_standard('public.delivery_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON delivery_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY delivery_setting_select ON delivery_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_delivery_setting WITH (security_invoker = true) AS SELECT * FROM delivery_setting WHERE deleted_at IS NULL;
GRANT SELECT ON delivery_setting, v_delivery_setting TO farmaerp_app;

-- Produto da taxa de entrega do grupo (ou nada).
CREATE FUNCTION app.delivery_fee_product(p_group_id uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.fee_product_id FROM public.delivery_setting s WHERE s.economic_group_id = p_group_id AND s.deleted_at IS NULL
$$;

-- Quem configura o Flow escolhe o produto da taxa (do próprio grupo). Os caixas recebem de novo os
-- dados das filiais.
CREATE FUNCTION app.set_delivery_fee_product(p_product_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  target record;
BEGIN
  IF group_id IS NULL OR NOT app.has_permission_anywhere('flow.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Taxa de entrega sem flow.manage.';
  END IF;
  IF p_product_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.product p WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  UPDATE public.delivery_setting s SET fee_product_id = p_product_id WHERE s.economic_group_id = group_id AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    INSERT INTO public.delivery_setting (economic_group_id, fee_product_id) VALUES (group_id, p_product_id);
  END IF;
  FOR target IN
    SELECT b.id FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE c.economic_group_id = group_id AND b.deleted_at IS NULL
  LOOP
    PERFORM app.mark_sync_change('fiscal', target.id, group_id, target.id);
  END LOOP;
END;
$$;

-- Produto da taxa para a tela (código e nome).
CREATE FUNCTION app.delivery_settings() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'fee_product_id', p.id, 'fee_product_code', p.code, 'fee_product_name', p.display_name)
    FROM (SELECT 1) one
    LEFT JOIN public.delivery_setting s ON s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
    LEFT JOIN public.product p ON p.id = s.fee_product_id
$$;

-- ===== Pagamento combinado e a forma da entrega =====

-- Pagamento da venda que o entregador recebe (a baixa é no D3).
ALTER TABLE sale_payment ADD COLUMN on_delivery boolean NOT NULL DEFAULT false;
CREATE INDEX sale_payment_on_delivery_idx ON sale_payment (sale_id) WHERE on_delivery AND deleted_at IS NULL;

ALTER TABLE sale_delivery
  ADD COLUMN mode text NOT NULL DEFAULT 'normal' CONSTRAINT sale_delivery_mode_check CHECK (mode IN ('normal', 'express', 'scheduled')),
  ADD COLUMN scheduled_for timestamptz,
  ADD COLUMN fee numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT sale_delivery_fee_check CHECK (fee >= 0),
  ADD COLUMN fee_source text CONSTRAINT sale_delivery_fee_source_check CHECK (fee_source IN ('flow', 'manual')),
  ADD COLUMN payment_on_delivery boolean NOT NULL DEFAULT false,
  -- Troco para (o cliente paga em dinheiro com esta nota).
  ADD COLUMN change_for numeric(12, 2) CONSTRAINT sale_delivery_change_for_check CHECK (change_for > 0 AND change_for <= 100000),
  ADD COLUMN reference text CONSTRAINT sale_delivery_reference_check
    CHECK (pg_catalog.length(pg_catalog.btrim(reference)) BETWEEN 1 AND 200),
  ADD CONSTRAINT sale_delivery_schedule_check CHECK ((mode = 'scheduled') = (scheduled_for IS NOT NULL));
DROP TRIGGER block_immutable_columns ON sale_delivery;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_delivery
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_id', 'address', 'contact_name', 'phone', 'note', 'mode', 'scheduled_for', 'fee',
    'fee_source', 'payment_on_delivery', 'change_for', 'reference');
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

-- Confere e limpa os dados da entrega vindos do terminal (venda ou orçamento). Devolve no formato
-- guardado; FA665 quando algo está fora do formato.
CREATE FUNCTION app.clean_delivery(p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  money constant text := '^\d{1,8}(\.\d{1,2})?$';
  phone text := app.clean_digits(p_data ->> 'phone');
  mode text := COALESCE(p_data ->> 'mode', 'normal');
  payment jsonb;
  payments jsonb := '[]'::jsonb;
  cash numeric := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_data -> 'address') IS DISTINCT FROM 'string'
     OR COALESCE(pg_catalog.length(app.clean_text(p_data ->> 'address')), 0) NOT BETWEEN 5 AND 500
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'phone'), 'null') NOT IN ('string', 'null')
     OR (pg_catalog.jsonb_typeof(p_data -> 'phone') = 'string' AND COALESCE(phone, '') !~ '^[0-9]{10,11}$')
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'contact_name'), 'null') NOT IN ('string', 'null')
     OR COALESCE(pg_catalog.length(app.clean_text(p_data ->> 'contact_name')), 0) > 120
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'note'), 'null') NOT IN ('string', 'null')
     OR COALESCE(pg_catalog.length(app.clean_text(p_data ->> 'note')), 0) > 500
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'reference'), 'null') NOT IN ('string', 'null')
     OR COALESCE(pg_catalog.length(app.clean_text(p_data ->> 'reference')), 0) > 200
     OR mode NOT IN ('normal', 'express', 'scheduled')
     OR (mode = 'scheduled') <> (p_data ->> 'scheduled_for' IS NOT NULL)
     OR (p_data ->> 'scheduled_for' IS NOT NULL AND (p_data ->> 'scheduled_for') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}')
     OR (p_data ? 'fee' AND (p_data ->> 'fee') !~ money)
     OR COALESCE(p_data ->> 'fee_source', 'manual') NOT IN ('flow', 'manual')
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'payment_on_delivery'), 'boolean') <> 'boolean'
     OR (p_data ? 'change_for' AND p_data -> 'change_for' <> 'null'::jsonb AND (p_data ->> 'change_for') !~ money)
     OR COALESCE(pg_catalog.jsonb_typeof(p_data -> 'payments'), 'array') <> 'array'
     OR pg_catalog.jsonb_array_length(COALESCE(p_data -> 'payments', '[]'::jsonb)) > 4 THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.' USING ERRCODE = 'FA665', DETAIL = 'Entrega fora do formato.';
  END IF;
  -- Formas combinadas (do orçamento; na venda, os pagamentos vêm na própria venda).
  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'payments', '[]'::jsonb)) LOOP
    IF (payment ->> 'method') IS NULL OR (payment ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
       OR (payment ->> 'amount') !~ money OR (payment ->> 'amount')::numeric <= 0 THEN
      RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.' USING ERRCODE = 'FA665', DETAIL = 'Forma combinada fora do formato.';
    END IF;
    IF payment ->> 'method' = 'cash' THEN
      cash := cash + (payment ->> 'amount')::numeric;
    END IF;
    payments := payments || pg_catalog.jsonb_build_object('method', payment ->> 'method', 'amount', (payment ->> 'amount')::numeric);
  END LOOP;
  IF (p_data ->> 'change_for')::numeric < cash THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.' USING ERRCODE = 'FA665', DETAIL = 'Troco para menor que o dinheiro.';
  END IF;
  RETURN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'address', app.clean_text(p_data ->> 'address'), 'contact_name', app.clean_text(p_data ->> 'contact_name'),
    'phone', phone, 'note', app.clean_text(p_data ->> 'note'), 'reference', app.clean_text(p_data ->> 'reference'),
    'mode', mode, 'scheduled_for', (p_data ->> 'scheduled_for')::timestamptz,
    'fee', COALESCE((p_data ->> 'fee')::numeric, 0), 'fee_source', p_data ->> 'fee_source',
    'payment_on_delivery', COALESCE((p_data ->> 'payment_on_delivery')::boolean, false),
    'change_for', (p_data ->> 'change_for')::numeric, 'payments', payments));
END;
$$;

-- ===== Orçamento com entrega =====

ALTER TABLE quote ADD COLUMN delivery jsonb CONSTRAINT quote_delivery_check CHECK (pg_catalog.jsonb_typeof(delivery) = 'object');
CREATE OR REPLACE VIEW v_quote WITH (security_invoker = true) AS SELECT * FROM quote WHERE deleted_at IS NULL;

-- Entrega do orçamento feito neste terminal (aberto): o caixa recebe junto ao puxar. Sem dados
-- (null), tira a entrega.
CREATE FUNCTION app.sync_apply_quote_delivery(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.quote;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'quote_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.' USING ERRCODE = 'FA665', DETAIL = 'Entrega do orçamento fora do formato.';
  END IF;
  SELECT q.* INTO target FROM public.quote q
   WHERE q.id = (p_payload ->> 'quote_id')::uuid AND q.terminal_id = p_terminal.id AND q.economic_group_id = p_group_id
     AND q.source = 'pdv' AND q.deleted_at IS NULL
   FOR UPDATE;
  IF target.id IS NULL THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.' USING ERRCODE = 'FA665', DETAIL = 'Orçamento não encontrado neste terminal.';
  END IF;
  -- Já vendido, cancelado ou trocado: a entrega não muda mais.
  IF target.status <> 'open' THEN
    RETURN;
  END IF;
  UPDATE public.quote q
     SET delivery = CASE WHEN p_payload -> 'delivery' IS NULL OR p_payload -> 'delivery' = 'null'::jsonb THEN NULL
                         ELSE app.clean_delivery(p_payload -> 'delivery') END
   WHERE q.id = target.id;
END;
$$;

CREATE OR REPLACE FUNCTION app.cash_expected(p_session_id uuid)
RETURNS TABLE (method text, expected numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT m.method,
         CASE WHEN m.method = 'cash' THEN
           cs.opening_float
           + COALESCE((SELECT pg_catalog.sum(p.amount - p.change_amount) FROM public.sale_payment p
                         JOIN public.sale s ON s.id = p.sale_id
                        WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL AND p.deleted_at IS NULL AND p.method = 'cash' AND NOT p.on_delivery), 0)
           + COALESCE((SELECT pg_catalog.sum(mv.amount) FROM public.cash_movement mv
                        WHERE mv.cash_session_id = cs.id AND mv.deleted_at IS NULL AND mv.kind = 'supply'), 0)
           + COALESCE((SELECT pg_catalog.sum(cp.amount) FROM public.credit_payment cp
                        WHERE cp.cash_session_id = cs.id AND cp.deleted_at IS NULL AND cp.method = 'cash'), 0)
           - COALESCE((SELECT pg_catalog.sum(mv.amount) FROM public.cash_movement mv
                        WHERE mv.cash_session_id = cs.id AND mv.deleted_at IS NULL AND mv.kind = 'withdrawal'), 0)
         ELSE
           COALESCE((SELECT pg_catalog.sum(p.amount) FROM public.sale_payment p
                       JOIN public.sale s ON s.id = p.sale_id
                      WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL AND p.deleted_at IS NULL AND p.method = m.method AND NOT p.on_delivery), 0)
           + COALESCE((SELECT pg_catalog.sum(cp.amount) FROM public.credit_payment cp
                        WHERE cp.cash_session_id = cs.id AND cp.deleted_at IS NULL AND cp.method = m.method), 0)
         END
    FROM public.cash_session cs
   CROSS JOIN (VALUES ('cash', 1), ('credit_card', 2), ('debit_card', 3), ('pix', 4)) AS m (method, position)
   WHERE cs.id = p_session_id
   ORDER BY m.position
$$;

CREATE OR REPLACE FUNCTION app.sync_apply_sale_delivery(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_sale public.sale;
  data jsonb;
  cash numeric;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'sale_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Entrega fora do formato.';
  END IF;
  -- Os pagamentos combinados são os da própria venda.
  data := app.clean_delivery(p_payload - 'sale_id' - 'payments');
  SELECT s.* INTO target_sale FROM public.sale s
   WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.terminal_id = p_terminal.id AND s.economic_group_id = p_group_id
     AND s.deleted_at IS NULL;
  IF target_sale.id IS NULL THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Venda não encontrada neste terminal.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.quote q WHERE q.id = target_sale.quote_id AND q.source = 'flow') THEN
    RAISE EXCEPTION 'Esta venda veio de um pedido do Flow, que já cuida da entrega.'
      USING ERRCODE = 'FA666', DETAIL = 'Entrega de venda do Flow.';
  END IF;
  -- Troco para: pelo menos o que vai em dinheiro.
  SELECT COALESCE(pg_catalog.sum(p.amount), 0) INTO cash FROM public.sale_payment p
   WHERE p.sale_id = target_sale.id AND p.method = 'cash' AND p.deleted_at IS NULL;
  IF (data ->> 'change_for')::numeric < cash THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Troco para menor que o dinheiro.';
  END IF;
  INSERT INTO public.sale_delivery (
    economic_group_id, branch_id, sale_id, address, contact_name, phone, note, status, mode, scheduled_for, fee, fee_source,
    payment_on_delivery, change_for, reference
  ) VALUES (
    p_group_id, target_sale.branch_id, target_sale.id, data ->> 'address', data ->> 'contact_name', data ->> 'phone', data ->> 'note',
    CASE WHEN target_sale.canceled_at IS NULL THEN 'pending' ELSE 'cancelled' END,
    data ->> 'mode', (data ->> 'scheduled_for')::timestamptz, (data ->> 'fee')::numeric, data ->> 'fee_source',
    (data ->> 'payment_on_delivery')::boolean, (data ->> 'change_for')::numeric, data ->> 'reference'
  )
  ON CONFLICT (sale_id) WHERE deleted_at IS NULL DO NOTHING;
  -- Pagar na entrega: dinheiro, cartão e PIX ficam com o entregador (fora do esperado do caixa).
  IF FOUND AND (data ->> 'payment_on_delivery')::boolean THEN
    UPDATE public.sale_payment p SET on_delivery = true
     WHERE p.sale_id = target_sale.id AND p.method IN ('cash', 'credit_card', 'debit_card', 'pix') AND p.deleted_at IS NULL;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_apply_item(
  p_terminal public.terminal, p_group_id uuid, p_kind text, p_item_id uuid, p_payload jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  CASE p_kind
    WHEN 'log' THEN
      PERFORM app.sync_apply_log(p_terminal, p_group_id, p_item_id, p_payload);
    WHEN 'cash_session_open' THEN
      PERFORM app.sync_apply_cash_open(p_terminal, p_group_id, p_payload);
    WHEN 'sale' THEN
      PERFORM app.sync_apply_sale(p_terminal, p_group_id, p_payload);
    WHEN 'sale_return' THEN
      PERFORM app.sync_apply_return(p_terminal, p_group_id, p_payload);
    WHEN 'quote' THEN
      PERFORM app.sync_apply_quote(p_terminal, p_group_id, p_payload);
    WHEN 'cash_movement' THEN
      PERFORM app.sync_apply_cash_movement(p_terminal, p_group_id, p_payload);
    WHEN 'cash_session_close' THEN
      PERFORM app.sync_apply_cash_close(p_terminal, p_group_id, p_payload);
    WHEN 'auth_event' THEN
      PERFORM app.sync_apply_auth_event(p_terminal, p_group_id, p_payload);
    WHEN 'face_enrollment' THEN
      PERFORM app.sync_apply_face_enrollment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_payment' THEN
      PERFORM app.sync_apply_credit_payment(p_terminal, p_group_id, p_payload);
    WHEN 'health_professional' THEN
      PERFORM app.sync_apply_pdv_prescriber(p_terminal, p_group_id, p_payload);
    WHEN 'nfce' THEN
      PERFORM app.sync_apply_nfce(p_terminal, p_group_id, p_payload);
    WHEN 'cart_discard' THEN
      PERFORM app.sync_apply_cart_discard(p_terminal, p_group_id, p_payload);
    WHEN 'sale_delivery' THEN
      PERFORM app.sync_apply_sale_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_quote(p_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  key text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_key, '')));
  found_quote public.quote;
BEGIN
  IF key ~ '^[0-9]{1,4}$' THEN
    SELECT q.* INTO found_quote FROM public.quote q
     WHERE q.branch_id = terminal_row.branch_id AND q.card_number = key::integer AND q.status = 'open' AND q.deleted_at IS NULL;
  ELSIF key ~ '^O[0-9]+-[0-9]{6,}$' OR key ~ '^F[0-9]{6,}$' THEN
    SELECT q.* INTO found_quote FROM public.quote q
     WHERE q.branch_id = terminal_row.branch_id AND q.code = key AND q.deleted_at IS NULL;
  END IF;
  IF found_quote.id IS NULL OR found_quote.status = 'cancelled' THEN
    RAISE EXCEPTION 'Orçamento não encontrado nesta loja.'
      USING ERRCODE = 'FA885', DETAIL = pg_catalog.format('Chave %s.', key);
  END IF;
  IF found_quote.status = 'converted' THEN
    RAISE EXCEPTION 'Este orçamento já virou venda.'
      USING ERRCODE = 'FA886', DETAIL = found_quote.code;
  END IF;
  IF found_quote.status = 'replaced' THEN
    RAISE EXCEPTION 'A plaquinha deste orçamento foi usada em outro orçamento.'
      USING ERRCODE = 'FA888', DETAIL = found_quote.code;
  END IF;
  IF found_quote.status = 'expired' OR found_quote.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION 'Este orçamento venceu.'
      USING ERRCODE = 'FA887', DETAIL = found_quote.code;
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'id', found_quote.id, 'code', found_quote.code, 'card_number', found_quote.card_number,
    'seller_id', found_quote.seller_id, 'customer_id', found_quote.customer_id, 'expires_at', found_quote.expires_at,
    'total', found_quote.total, 'source', found_quote.source, 'fulfillment', found_quote.fulfillment,
    'delivery_address', found_quote.delivery_address, 'prepaid', found_quote.prepaid,
    'customer_note', found_quote.customer_note, 'contact_name', found_quote.contact_name,
    'contact_phone', found_quote.contact_phone,
    'delivery', found_quote.delivery,
    'items', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', i.product_id, 'quantity', i.quantity, 'unit_price', i.unit_price,
        'discount', i.discount, 'total', i.total,
        'release', CASE WHEN i.released_by IS NULL THEN NULL
                        ELSE pg_catalog.jsonb_build_object('supervisor_id', i.released_by, 'reason', i.release_reason) END,
        'zero_stock_release', CASE WHEN i.stock_released_by IS NULL THEN NULL
                                   ELSE pg_catalog.jsonb_build_object('supervisor_id', i.stock_released_by, 'stock', i.stock_release_balance) END
      ) ORDER BY i.line)
        FROM public.quote_item i WHERE i.quote_id = found_quote.id AND i.deleted_at IS NULL
    )
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION app.sync_apply_sale(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  fee_product uuid := app.delivery_fee_product(p_group_id);
  uuid_v7 constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  sale_id uuid;
  sale_at timestamptz;
  operator_id uuid;
  buyer_id uuid;
  seller uuid;
  from_quote uuid;
  credit public.sale_return;
  credit_used numeric;
  credit_problem text;
  quote_row public.quote;
  merged uuid;
  item jsonb;
  payment jsonb;
  item_id uuid;
  product_row public.product;
  line_gross numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  sum_items numeric := 0;
  sum_paid numeric := 0;
  sum_change numeric := 0;
  lines integer[] := '{}';
  central numeric;
  percent numeric;
  rule_max numeric;
  operator_limit numeric;
  releaser uuid;
  releaser_limit numeric;
  allocation record;
  balance numeric;
  status_now text;
  terminal_number smallint;
  auto numeric;
  pbm_problem text;
  manual numeric;
  sale_lines jsonb := '[]'::jsonb;
  expected jsonb;
  expected_cents numeric;
BEGIN
  -- Forma geral.
  IF (p_payload ->> 'id') !~ uuid_v7
     OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'operator_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload ->> 'seller_id') !~ uuid_any
     OR (p_payload ->> 'quote_id') !~ uuid_any
     OR (p_payload ->> 'number') !~ '^[1-9][0-9]{0,8}$'
     OR p_payload ->> 'sold_at' IS NULL
     OR (p_payload ->> 'sold_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR (p_payload ->> 'fiscal_model') NOT IN ('65', '55')
     OR pg_catalog.jsonb_typeof(p_payload -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'items') NOT BETWEEN 1 AND 999
     OR pg_catalog.jsonb_typeof(p_payload -> 'payments') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'payments') NOT BETWEEN 1 AND 20
     OR (p_payload ->> 'subtotal') !~ money OR (p_payload ->> 'discount_total') !~ money
     OR (p_payload ->> 'total') !~ money
     OR (p_payload ? 'coupon' AND p_payload -> 'coupon' <> 'null'::jsonb
         AND (pg_catalog.jsonb_typeof(p_payload -> 'coupon') <> 'string' OR pg_catalog.length(p_payload ->> 'coupon') > 40)) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Venda fora do formato.';
  END IF;
  sale_id := (p_payload ->> 'id')::uuid;
  operator_id := (p_payload ->> 'operator_id')::uuid;
  buyer_id := (p_payload ->> 'customer_id')::uuid;
  seller := (p_payload ->> 'seller_id')::uuid;
  from_quote := (p_payload ->> 'quote_id')::uuid;
  BEGIN
    sale_at := (p_payload ->> 'sold_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data da venda impossível.';
  END;

  IF EXISTS (SELECT 1 FROM public.sale s WHERE s.id = sale_id)
     OR EXISTS (
       SELECT 1 FROM public.sale s
        WHERE s.terminal_id = p_terminal.id AND s.number = (p_payload ->> 'number')::bigint AND s.deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('Venda %s, número %s.', sale_id, p_payload ->> 'number');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.cash_session s
     WHERE s.id = (p_payload ->> 'cash_session_id')::uuid AND s.terminal_id = p_terminal.id AND s.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Turno de caixa desconhecido neste terminal.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = operator_id AND u.economic_group_id = p_group_id)
     OR (buyer_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = buyer_id AND c.economic_group_id = p_group_id
     ))
     OR (seller IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.user_account u WHERE u.id = seller AND u.economic_group_id = p_group_id
     ))
     OR (from_quote IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.quote q WHERE q.id = from_quote AND q.economic_group_id = p_group_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Operador, vendedor, cliente ou orçamento fora do grupo.';
  END IF;

  -- Itens: forma, produto do grupo e contas.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'id') !~ uuid_v7 OR (item ->> 'product_id') !~ uuid_any
       OR (item ->> 'barcode_id') !~ uuid_any OR (item ->> 'batch_id') !~ uuid_any
       OR (item ->> 'line') !~ '^[1-9][0-9]{0,2}$'
       OR (item ->> 'quantity') !~ '^\d{1,11}(\.\d{1,3})?$' OR (item ->> 'quantity')::numeric <= 0
       OR (item ->> 'unit_price') !~ money OR (item ->> 'discount') !~ money OR (item ->> 'total') !~ money
       OR (item ->> 'auto_discount') !~ money
       OR (item ? 'discount_rules' AND item -> 'discount_rules' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'discount_rules') <> 'array'
             OR pg_catalog.jsonb_array_length(item -> 'discount_rules') > 20
             OR EXISTS (
               SELECT 1 FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r
                WHERE pg_catalog.jsonb_typeof(r.value) <> 'object' OR (r.value ->> 'rule_id') !~ uuid_any
                   OR (r.value ->> 'amount') !~ money OR (r.value ->> 'amount')::numeric <= 0)
             OR (SELECT COALESCE(pg_catalog.sum((r.value ->> 'amount')::numeric), 0)
                   FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r)
                <> COALESCE((item ->> 'auto_discount')::numeric, 0)))
       OR (COALESCE((item ->> 'auto_discount')::numeric, 0) > 0
           AND (item -> 'discount_rules' IS NULL OR item -> 'discount_rules' = 'null'::jsonb))
       OR COALESCE((item ->> 'auto_discount')::numeric, 0) > COALESCE((item ->> 'discount')::numeric, 0)
       -- PBM: a autorização e o desconto do programa, que não passa do desconto do item junto com os automáticos.
       OR (item ? 'pbm' AND item -> 'pbm' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'pbm') <> 'object'
             OR (item -> 'pbm' ->> 'authorization_id') IS NULL OR (item -> 'pbm' ->> 'discount') IS NULL
             OR (item -> 'pbm' ->> 'authorization_id') !~ uuid_any
             OR (item -> 'pbm' ->> 'discount') !~ money
             OR (item -> 'pbm' ->> 'discount')::numeric + COALESCE((item ->> 'auto_discount')::numeric, 0)
                > COALESCE((item ->> 'discount')::numeric, 0)))
       OR (item ->> 'line')::integer = ANY (lines) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Item fora do formato.';
    END IF;
    lines := lines || (item ->> 'line')::integer;
    IF NOT EXISTS (
         SELECT 1 FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid AND p.economic_group_id = p_group_id
       )
       OR (item ->> 'barcode_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_barcode pb
          WHERE pb.id = (item ->> 'barcode_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
       ))
       OR (item ->> 'batch_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_batch pb
          WHERE pb.id = (item ->> 'batch_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
            AND pb.branch_id = p_terminal.branch_id AND pb.deleted_at IS NULL
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Item da linha %s.', item ->> 'line');
    END IF;
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r
       WHERE NOT EXISTS (
         SELECT 1 FROM public.discount_rule d WHERE d.id = (r.value ->> 'rule_id')::uuid AND d.economic_group_id = p_group_id
       )
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Regra de desconto do item da linha %s.', item ->> 'line');
    END IF;
    line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
    IF (item ->> 'discount')::numeric > line_gross
       OR (item ->> 'total')::numeric <> line_gross - (item ->> 'discount')::numeric THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Conta do item da linha %s.', item ->> 'line');
    END IF;
    IF item ? 'zero_stock_release' AND item -> 'zero_stock_release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'zero_stock_release') <> 'object'
         OR (item -> 'zero_stock_release' ->> 'supervisor_id') !~ uuid_any
         OR (item -> 'zero_stock_release' ->> 'minutes_offline') !~ '^[0-9]{1,7}$'
         OR (item -> 'zero_stock_release' ->> 'stock') !~ '^-?\d{1,9}(\.\d{1,3})?$'
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Venda sem estoque do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Quem autorizou a venda sem estoque está fora do grupo.';
    END IF;
    -- Item de orçamento juntado no caixa: o vendedor e o orçamento de origem.
    IF (item ->> 'seller_id') !~ uuid_any OR (item ->> 'quote_id') !~ uuid_any THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Vendedor ou orçamento do item da linha %s.', item ->> 'line');
    END IF;
    IF (item ->> 'seller_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u WHERE u.id = (item ->> 'seller_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item ->> 'quote_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.quote q WHERE q.id = (item ->> 'quote_id')::uuid AND q.economic_group_id = p_group_id
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Vendedor ou orçamento do item fora do grupo.';
    END IF;
    -- Controlado: objeto com o identificador, a situação e quem liberou; o resto a tabela confere.
    IF item ? 'controlled' AND item -> 'controlled' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'controlled') <> 'object'
         OR (item -> 'controlled' ->> 'id') !~ uuid_v7
         OR (item -> 'controlled' ->> 'pharmacist_id') !~ uuid_any
         OR item -> 'controlled' ->> 'status' IS NULL
         OR (item -> 'controlled' ->> 'status') NOT IN ('complete', 'pending')
       ) THEN
      RAISE EXCEPTION 'Os dados do controlado vendido estão incompletos ou inválidos.'
        USING ERRCODE = 'FA990', DETAIL = pg_catalog.format('Controlado do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'controlled' ->> 'pharmacist_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'controlled' ->> 'pharmacist_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Farmacêutico fora do grupo.';
    END IF;
    IF item ? 'release' AND item -> 'release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'release') <> 'object'
         OR (item -> 'release' ->> 'supervisor_id') !~ uuid_any
         OR pg_catalog.length(pg_catalog.btrim(COALESCE(item -> 'release' ->> 'reason', ''))) NOT BETWEEN 1 AND 500
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Liberação do item da linha %s.', item ->> 'line');
    END IF;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + (item ->> 'discount')::numeric;
    sum_items := sum_items + (item ->> 'total')::numeric;
  END LOOP;

  -- Pagamentos.
  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    IF pg_catalog.jsonb_typeof(payment) IS DISTINCT FROM 'object'
       OR (payment ->> 'id') !~ uuid_v7
       OR payment ->> 'method' IS NULL
       OR (payment ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix', 'agreement', 'return_credit', 'store_credit', 'cashback')
       OR (payment ->> 'amount') !~ money OR (payment ->> 'amount')::numeric <= 0
       OR (payment ->> 'change') !~ money
       OR COALESCE((payment ->> 'change')::numeric, 0) >= (payment ->> 'amount')::numeric
       OR (COALESCE((payment ->> 'change')::numeric, 0) > 0 AND payment ->> 'method' <> 'cash')
       OR pg_catalog.length(payment ->> 'card_brand') > 30 OR pg_catalog.length(payment ->> 'authorization_code') > 30
       OR (payment ->> 'agreement_id') !~ uuid_any OR pg_catalog.length(payment ->> 'agreement_registration') > 40
       OR ((payment ->> 'method') = 'agreement') <> (payment ->> 'agreement_id' IS NOT NULL)
       OR (payment ->> 'return_id') !~ uuid_any
       OR ((payment ->> 'method') = 'return_credit') <> (payment ->> 'return_id' IS NOT NULL)
       OR (payment ->> 'dependent_id') !~ uuid_any
       OR ((payment ->> 'method') = 'store_credit') <> (payment -> 'installments' IS NOT NULL)
       OR (payment ->> 'dependent_id' IS NOT NULL AND (payment ->> 'method') <> 'store_credit')
       OR (payment ->> 'reservation_id') !~ uuid_any
       OR ((payment ->> 'method') = 'cashback') <> (payment ->> 'reservation_id' IS NOT NULL)
       OR (payment ->> 'method' = 'cashback' AND buyer_id IS NULL)
       OR (payment -> 'release' IS NOT NULL AND payment -> 'release' <> 'null'::jsonb AND (
             (payment ->> 'method') <> 'store_credit' OR pg_catalog.jsonb_typeof(payment -> 'release') <> 'object'
             OR (payment -> 'release' ->> 'supervisor_id') !~ uuid_any
             OR pg_catalog.length(payment -> 'release' ->> 'reason') > 500)) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Pagamento fora do formato.';
    END IF;
    -- Crediário: parcelas no formato e cliente com conta.
    IF payment ->> 'method' = 'store_credit' THEN
      IF NOT app.credit_installments_valid(payment, sale_at) THEN
        RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
          USING ERRCODE = 'FA962', DETAIL = 'Parcelas do crediário fora do formato.';
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM public.credit_account a
         WHERE a.customer_id = buyer_id AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
      ) THEN
        RAISE EXCEPTION 'Este cliente não tem crediário.'
          USING ERRCODE = 'FA834', DETAIL = 'Venda no crediário sem conta do cliente.';
      END IF;
      IF payment ->> 'dependent_id' IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.customer_dependent d
         WHERE d.id = (payment ->> 'dependent_id')::uuid AND d.economic_group_id = p_group_id
      ) THEN
        RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
          USING ERRCODE = 'FA004', DETAIL = 'Dependente do crediário fora do grupo.';
      END IF;
    END IF;
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.agreement a WHERE a.id = (payment ->> 'agreement_id')::uuid AND a.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Convênio fora do grupo.';
    END IF;
    IF payment ->> 'return_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid AND r.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Devolução do crédito fora do grupo.';
    END IF;
    sum_paid := sum_paid + (payment ->> 'amount')::numeric;
    sum_change := sum_change + COALESCE((payment ->> 'change')::numeric, 0);
  END LOOP;

  IF (p_payload ->> 'subtotal')::numeric <> sum_gross OR (p_payload ->> 'discount_total')::numeric <> sum_discount
     OR (p_payload ->> 'total')::numeric <> sum_items OR sum_paid - sum_change <> sum_items THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = pg_catalog.format(
        'Totais: bruto %s/%s, desconto %s/%s, total %s/%s, pago %s menos troco %s.',
        p_payload ->> 'subtotal', sum_gross, p_payload ->> 'discount_total', sum_discount,
        p_payload ->> 'total', sum_items, sum_paid, sum_change);
  END IF;

  -- Conferida: grava.
  SELECT t.number INTO terminal_number FROM public.terminal t WHERE t.id = p_terminal.id;
  INSERT INTO public.sale (
    id, economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, customer_id, sold_at,
    fiscal_model, subtotal, discount_total, total, seller_id, quote_id, coupon
  ) VALUES (
    sale_id, p_group_id, p_terminal.branch_id, p_terminal.id, (p_payload ->> 'cash_session_id')::uuid,
    (p_payload ->> 'number')::bigint,
    terminal_number || '-' || pg_catalog.lpad(p_payload ->> 'number', 6, '0'),
    operator_id, buyer_id, sale_at, p_payload ->> 'fiscal_model', sum_gross, sum_discount, sum_items, seller, from_quote,
    NULLIF(pg_catalog.upper(pg_catalog.btrim(p_payload ->> 'coupon')), '')
  );
  -- Orçamento aberto e válido na hora da venda, da mesma loja: vira venda. Senão, a venda vale e
  -- fica o alerta (outro caixa já fechou, venceu ou a plaquinha foi para outro orçamento).
  -- Orçamentos juntados no caixa: todos (o da venda e os dos itens) viram esta venda.
  FOR merged IN
    SELECT DISTINCT x.quote_id FROM (
      SELECT from_quote AS quote_id
      UNION ALL
      SELECT (value ->> 'quote_id')::uuid FROM pg_catalog.jsonb_array_elements(p_payload -> 'items')
    ) x WHERE x.quote_id IS NOT NULL
  LOOP
    SELECT q.* INTO quote_row FROM public.quote q WHERE q.id = merged FOR UPDATE;
    IF quote_row.status = 'open' AND quote_row.expires_at > sale_at AND quote_row.branch_id = p_terminal.branch_id THEN
      UPDATE public.quote SET status = 'converted', converted_sale_id = sale_id WHERE id = merged;
    ELSE
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'quote_status', pg_catalog.jsonb_build_object(
        'quote_code', quote_row.code,
        'status', CASE WHEN quote_row.branch_id <> p_terminal.branch_id THEN 'other_branch'
                       WHEN quote_row.status = 'open' THEN 'expired' ELSE quote_row.status END
      ));
    END IF;
  END LOOP;
  -- Vendedor precisa poder orçar ou vender na filial; sem isso, a venda vale e vira alerta.
  IF seller IS NOT NULL
     AND NOT app.user_has_permission(seller, 'sales.quote', p_terminal.branch_id)
     AND NOT app.user_has_permission(seller, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'seller_permission', pg_catalog.jsonb_build_object('seller_id', seller));
  END IF;

  IF NOT app.user_has_permission(operator_id, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'operator_permission', pg_catalog.jsonb_build_object('operator_id', operator_id));
  END IF;
  operator_limit := app.user_limit(operator_id, p_terminal.branch_id, 'sale_discount');

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') ORDER BY (value ->> 'line')::integer LOOP
    item_id := (item ->> 'id')::uuid;
    SELECT p.* INTO product_row FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid;
    central := app.effective_price_at(product_row.id, p_terminal.branch_id, sale_at);
    INSERT INTO public.sale_item (
      id, economic_group_id, sale_id, line, product_id, barcode_id, quantity, unit_price, central_price, discount, total, batch_id,
      auto_discount, seller_id, quote_id, pbm_authorization_id, pbm_discount
    ) VALUES (
      item_id, p_group_id, sale_id, (item ->> 'line')::smallint, product_row.id, (item ->> 'barcode_id')::uuid,
      (item ->> 'quantity')::numeric, (item ->> 'unit_price')::numeric, central, (item ->> 'discount')::numeric,
      (item ->> 'total')::numeric, (item ->> 'batch_id')::uuid, COALESCE((item ->> 'auto_discount')::numeric, 0),
      COALESCE((item ->> 'seller_id')::uuid, seller), (item ->> 'quote_id')::uuid,
      (SELECT a.id FROM public.pbm_authorization a
        WHERE a.id = (item -> 'pbm' ->> 'authorization_id')::uuid AND a.economic_group_id = p_group_id),
      COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0)
    );
    -- PBM que não confere com a autorização confirmada no programa: a venda vale e fica o alerta.
    IF item -> 'pbm' ->> 'authorization_id' IS NOT NULL THEN
      pbm_problem := app.pbm_sale_item_problem(p_terminal, p_group_id, sale_id, item);
      IF pbm_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'pbm', pg_catalog.jsonb_build_object(
          'problem', pbm_problem, 'authorization_id', item -> 'pbm' ->> 'authorization_id', 'discount', (item -> 'pbm' ->> 'discount')::numeric));
      END IF;
    END IF;
    INSERT INTO public.sale_item_discount (economic_group_id, sale_item_id, discount_rule_id, amount)
    SELECT p_group_id, item_id, (r.value ->> 'rule_id')::uuid, (r.value ->> 'amount')::numeric
      FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r;
    sale_lines := sale_lines || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'line', (item ->> 'line')::integer, 'product_id', product_row.id,
      'quantity', (item ->> 'quantity')::numeric, 'unit_price', (item ->> 'unit_price')::numeric));

    IF central IS DISTINCT FROM (item ->> 'unit_price')::numeric AND product_row.id IS DISTINCT FROM fee_product THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'price_divergence',
              pg_catalog.jsonb_build_object('pdv_price', (item ->> 'unit_price')::numeric, 'central_price', central));
    END IF;

    SELECT s.status INTO status_now FROM public.product_branch_status s
     WHERE s.product_id = product_row.id AND s.branch_id = p_terminal.branch_id AND s.deleted_at IS NULL;
    IF product_row.deleted_at IS NOT NULL OR status_now IS DISTINCT FROM 'active' AND status_now IS DISTINCT FROM 'on_order' THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'product_status',
              pg_catalog.jsonb_build_object('status', COALESCE(status_now, 'unknown'), 'deleted', product_row.deleted_at IS NOT NULL));
    END IF;

    -- Desconto manual (o que passa dos automáticos): regra do produto e limite do operador, com a
    -- liberação feita no PDV.
    -- O desconto do PBM é do programa: não conta como desconto manual.
    manual := (item ->> 'discount')::numeric - COALESCE((item ->> 'auto_discount')::numeric, 0)
              - COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0);
    IF manual > 0 THEN
      line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
      percent := round(manual * 100 / line_gross, 4);
      SELECT r.value INTO rule_max FROM app.resolve_product_rule('max_discount', product_row.id, p_terminal.branch_id, sale_at) r;
      releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
      -- Acima da regra do produto: vale se o operador ou o supervisor que liberou pode passar dela.
      IF rule_max IS NOT NULL AND percent > rule_max
         AND NOT app.user_has_permission(operator_id, 'sales.discount_override', p_terminal.branch_id)
         AND NOT (releaser IS NOT NULL AND releaser <> operator_id
                  AND app.user_has_permission(releaser, 'sales.discount_override', p_terminal.branch_id)) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_rule',
                pg_catalog.jsonb_build_object('percent', percent, 'rule_max', rule_max));
      END IF;
      IF operator_limit IS NOT NULL AND percent > operator_limit THEN
        releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
        releaser_limit := CASE WHEN releaser IS NOT NULL THEN app.user_limit(releaser, p_terminal.branch_id, 'sale_discount') END;
        IF releaser IS NULL OR releaser = operator_id
           OR NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = releaser AND u.economic_group_id = p_group_id)
           OR (releaser_limit IS NOT NULL AND percent > releaser_limit) THEN
          INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
          VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_limit',
                  pg_catalog.jsonb_build_object('percent', percent, 'operator_limit', operator_limit,
                                                'supervisor_id', releaser, 'supervisor_limit', releaser_limit));
        ELSE
          INSERT INTO public.supervisor_release (
            economic_group_id, branch_id, action, limit_type_id, requested_by, released_by, value, requester_limit,
            releaser_limit, reason, reference_id
          )
          SELECT p_group_id, p_terminal.branch_id, 'sales.discount', t.id, operator_id, releaser, percent, operator_limit,
                 releaser_limit, pg_catalog.btrim(item -> 'release' ->> 'reason'), item_id
            FROM public.limit_type t WHERE t.code = 'sale_discount' AND t.deleted_at IS NULL;
        END IF;
      END IF;
    END IF;

    -- Controlado: registro da dispensação (receita, comprador, lote, farmacêutico) ou alerta.
    IF item -> 'controlled' IS NOT NULL AND item -> 'controlled' <> 'null'::jsonb THEN
      PERFORM app.record_controlled_dispensing(p_terminal, p_group_id, sale_id, item_id, product_row, item, sale_at);
    ELSIF (SELECT cp.controlled_class FROM public.catalog_product cp WHERE cp.id = product_row.catalog_product_id) IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'controlled_missing', '{}'::jsonb);
    END IF;

    -- Venda com estoque negativo liberada (quem vendeu com a permissão ou o supervisor; com ou sem
    -- internet): fica o registro completo, com o saldo da hora.
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'offline_zero_stock', pg_catalog.jsonb_build_object(
        'supervisor_id', (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid,
        'supervisor_allowed', app.user_has_permission(
          (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid, 'sales.zero_stock_release', p_terminal.branch_id),
        'minutes_offline', (item -> 'zero_stock_release' ->> 'minutes_offline')::integer,
        'stock', (item -> 'zero_stock_release' ->> 'stock')::numeric
      ));
    END IF;

    -- Taxa de entrega é serviço: não mexe no estoque.
    IF product_row.id IS DISTINCT FROM fee_product THEN
      -- Estoque: o lote do PDV, ou o vencimento mais próximo.
      IF item ->> 'batch_id' IS NOT NULL THEN
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, (item ->> 'batch_id')::uuid, 'sale',
                -(item ->> 'quantity')::numeric, sale_at, item_id);
      ELSIF app.batch_required(product_row.id, p_terminal.branch_id) THEN
        FOR allocation IN SELECT * FROM app.allocate_sale_batches(p_terminal.branch_id, product_row.id, (item ->> 'quantity')::numeric) LOOP
          INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
          VALUES (p_group_id, p_terminal.branch_id, product_row.id, allocation.batch_id, 'sale', -allocation.quantity, sale_at, item_id);
        END LOOP;
      ELSE
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, 'sale', -(item ->> 'quantity')::numeric, sale_at, item_id);
      END IF;
      balance := app.branch_stock_quantity(product_row.id, p_terminal.branch_id);
      IF balance < 0 OR EXISTS (
        SELECT 1 FROM public.stock_balance sb
          JOIN public.stock_movement m ON m.sale_item_id = item_id AND m.batch_id IS NOT DISTINCT FROM sb.batch_id
         WHERE sb.branch_id = p_terminal.branch_id AND sb.product_id = product_row.id AND sb.deleted_at IS NULL AND sb.quantity < 0
      ) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'negative_stock', pg_catalog.jsonb_build_object('balance', balance));
      END IF;
    END IF;
  END LOOP;

  -- Descontos automáticos: a central refaz a conta com as regras da hora da venda. Deu mais que o
  -- esperado: a venda vale e fica o alerta.
  expected := app.auto_discounts(p_terminal.branch_id, sale_lines, pg_catalog.jsonb_build_object(
    'at', sale_at,
    'payment_methods', (SELECT pg_catalog.jsonb_agg(p.value ->> 'method') FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p),
    'customer_id', buyer_id,
    'agreement_ids', COALESCE((
      SELECT pg_catalog.jsonb_agg(DISTINCT p.value ->> 'agreement_id')
        FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p WHERE p.value ->> 'agreement_id' IS NOT NULL
    ), '[]'::jsonb),
    'coupon', p_payload ->> 'coupon'
  ));
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    auto := COALESCE((item ->> 'auto_discount')::numeric, 0);
    CONTINUE WHEN auto = 0;
    SELECT (e.value ->> 'total_cents')::numeric INTO expected_cents
      FROM pg_catalog.jsonb_array_elements(expected) e WHERE (e.value ->> 'line')::integer = (item ->> 'line')::integer;
    IF auto * 100 > COALESCE(expected_cents, 0) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, (item ->> 'id')::uuid, 'auto_discount', pg_catalog.jsonb_build_object(
        'pdv_discount', auto, 'expected_discount', COALESCE(expected_cents, 0) / 100, 'rules', item -> 'discount_rules'));
    END IF;
  END LOOP;

  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    INSERT INTO public.sale_payment (
      id, economic_group_id, sale_id, method, amount, change_amount, card_brand, authorization_code, agreement_id,
      agreement_registration, return_id
    ) VALUES (
      (payment ->> 'id')::uuid, p_group_id, sale_id, payment ->> 'method', (payment ->> 'amount')::numeric,
      COALESCE((payment ->> 'change')::numeric, 0), NULLIF(pg_catalog.btrim(payment ->> 'card_brand'), ''),
      NULLIF(pg_catalog.btrim(payment ->> 'authorization_code'), ''), (payment ->> 'agreement_id')::uuid,
      NULLIF(pg_catalog.btrim(payment ->> 'agreement_registration'), ''), (payment ->> 'return_id')::uuid
    );
    -- Crédito de devolução: da loja, de crédito e com saldo. Senão, a venda vale (já aconteceu) e fica o alerta.
    IF payment ->> 'return_id' IS NOT NULL THEN
      SELECT r.* INTO credit FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid FOR UPDATE;
      SELECT COALESCE(pg_catalog.sum(sp.amount), 0) INTO credit_used
        FROM public.sale_payment sp WHERE sp.return_id = credit.id AND sp.deleted_at IS NULL;
      credit_problem := CASE
        WHEN credit.branch_id <> p_terminal.branch_id THEN 'other_branch'
        WHEN credit.destination <> 'credit' THEN 'not_credit'
        WHEN credit_used > credit.refund_amount THEN 'balance'
      END;
      IF credit_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, 'return_credit', pg_catalog.jsonb_build_object(
          'return_code', credit.code, 'problem', credit_problem, 'amount', (payment ->> 'amount')::numeric,
          'balance', credit.refund_amount - (credit_used - (payment ->> 'amount')::numeric)
        ));
      END IF;
    END IF;
    IF payment ->> 'method' = 'store_credit' THEN
      PERFORM app.credit_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, payment);
    END IF;
    -- Convênio sem o cliente vinculado a ele (ou sem cliente): a venda vale, a retaguarda confere.
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_link',
              pg_catalog.jsonb_build_object('agreement_id', payment ->> 'agreement_id'));
    ELSIF payment ->> 'agreement_id' IS NOT NULL AND app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid) > (
      SELECT ca.credit_limit FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
       ORDER BY ca.created_at DESC LIMIT 1
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_limit', pg_catalog.jsonb_build_object(
        'agreement_id', payment ->> 'agreement_id', 'amount', (payment ->> 'amount')::numeric,
        'used', app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid)));
    END IF;
  END LOOP;
  PERFORM app.cashback_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, p_payload);
END;
$$;

CREATE OR REPLACE FUNCTION app.flow_delivery_claim(p_limit integer) RETURNS TABLE (
  out_id uuid, out_branch_id uuid, out_action text, out_key bytea, out_external_id text, out_payload jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  UPDATE public.sale_delivery d SET status = 'failed', last_error = 'fila antiga'
   WHERE d.status = 'pending' AND d.deleted_at IS NULL
     AND d.created_at < (SELECT pg_catalog.min(k.created_at) FROM public.branch_flow_key k WHERE k.branch_id = d.branch_id)
                        - interval '24 hours';
  UPDATE public.sale_delivery d
     SET status = CASE WHEN d.status = 'pending' THEN 'failed' ELSE 'cancel_failed' END,
         last_error = 'tentativas esgotadas', locked_until = NULL
   WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.attempts >= 48
     AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now());
  RETURN QUERY
    WITH due AS (
      SELECT d.id FROM public.sale_delivery d
        JOIN public.branch_flow_key k ON k.branch_id = d.branch_id AND k.deleted_at IS NULL
       WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.next_attempt_at <= pg_catalog.now()
         AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now())
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
       ORDER BY d.next_attempt_at, d.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF d SKIP LOCKED
    ), claimed AS (
      UPDATE public.sale_delivery d SET locked_until = pg_catalog.now() + interval '5 minutes', attempts = d.attempts + 1
        FROM due WHERE d.id = due.id
      RETURNING d.*
    )
    SELECT c.id, c.branch_id, CASE WHEN c.status = 'pending' THEN 'create' ELSE 'cancel' END, k.encrypted_key, c.external_id,
           CASE WHEN c.status = 'pending' THEN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
             'id', c.id,
             'sale', pg_catalog.jsonb_build_object(
               'code', s.code, 'sold_at', s.sold_at, 'total', s.total::text,
               'items', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'description', p.display_name, 'quantity', pg_catalog.trim_scale(i.quantity)::text) ORDER BY i.line)
                   FROM public.sale_item i JOIN public.product p ON p.id = i.product_id
                  WHERE i.sale_id = s.id AND i.deleted_at IS NULL), '[]'::jsonb)),
             'recipient', pg_catalog.jsonb_build_object('name', c.contact_name, 'phone', c.phone),
             'address', c.address, 'note', c.note, 'paid', NOT c.payment_on_delivery,
             'amount_to_collect', COALESCE((SELECT pg_catalog.sum(p.amount) FROM public.sale_payment p
                                             WHERE p.sale_id = c.sale_id AND p.on_delivery AND p.deleted_at IS NULL), 0)::numeric(12, 2)::text))
           ELSE pg_catalog.jsonb_build_object('reason', 'sale_cancelled') END
      FROM claimed c
      JOIN public.branch_flow_key k ON k.branch_id = c.branch_id AND k.deleted_at IS NULL
      JOIN public.sale s ON s.id = c.sale_id
     ORDER BY c.next_attempt_at, c.id;
END;
$$;


REVOKE ALL ON FUNCTION app.delivery_fee_product(uuid), app.clean_delivery(jsonb), app.sync_apply_quote_delivery(public.terminal, uuid, jsonb)
  FROM PUBLIC;
REVOKE ALL ON FUNCTION app.set_delivery_fee_product(uuid), app.delivery_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_delivery_fee_product(uuid), app.delivery_settings() TO farmaerp_app;
