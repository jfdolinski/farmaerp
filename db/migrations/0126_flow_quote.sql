-- Up Migration

-- Etapa 9 (Flow): o pedido feito no Flow desce como orçamento no caixa da loja escolhida. Até aqui
-- só o PDV criava orçamento; agora a central cria o de origem "flow", sem terminal nem vendedor, com
-- o código F + número da loja. O pedido é reconhecido pelo número dele no Flow: chegar duas vezes
-- não duplica. O caixa puxa como os outros e emite a NFC-e.

ALTER TABLE quote
  ADD COLUMN source text NOT NULL DEFAULT 'pdv' CONSTRAINT quote_source_check CHECK (source IN ('pdv', 'flow')),
  ADD COLUMN external_id text CONSTRAINT quote_external_id_check
    CHECK (pg_catalog.length(external_id) BETWEEN 1 AND 100 AND external_id !~ '[[:cntrl:][:space:]]'),
  -- Retirar na loja ou entregar; o endereço só na entrega.
  ADD COLUMN fulfillment text CONSTRAINT quote_fulfillment_check CHECK (fulfillment IN ('pickup', 'delivery')),
  ADD COLUMN delivery_address text CONSTRAINT quote_delivery_address_check
    CHECK (pg_catalog.length(pg_catalog.btrim(delivery_address)) BETWEEN 1 AND 500),
  -- Já pago no Flow: o caixa só confere e emite a nota.
  ADD COLUMN prepaid boolean NOT NULL DEFAULT false,
  ADD COLUMN customer_note text CONSTRAINT quote_customer_note_check
    CHECK (pg_catalog.length(pg_catalog.btrim(customer_note)) BETWEEN 1 AND 500),
  -- Quem fez o pedido (para o caixa e a entrega), mesmo sem cadastro.
  ADD COLUMN contact_name text CONSTRAINT quote_contact_name_check
    CHECK (pg_catalog.length(pg_catalog.btrim(contact_name)) BETWEEN 1 AND 120),
  ADD COLUMN contact_phone text CONSTRAINT quote_contact_phone_check CHECK (contact_phone ~ '^[0-9]{10,11}$');

ALTER TABLE quote ALTER COLUMN terminal_id DROP NOT NULL, ALTER COLUMN seller_id DROP NOT NULL;
ALTER TABLE quote DROP CONSTRAINT quote_code_check;
ALTER TABLE quote ADD CONSTRAINT quote_code_check CHECK (code ~ '^O[0-9]+-[0-9]{6,}$' OR code ~ '^F[0-9]{6,}$');
-- Do PDV: terminal e vendedor, nada do Flow. Do Flow: sem terminal, vendedor nem plaquinha.
ALTER TABLE quote ADD CONSTRAINT quote_source_shape_check CHECK (
  CASE source
    WHEN 'pdv' THEN terminal_id IS NOT NULL AND seller_id IS NOT NULL AND code ~ '^O' AND external_id IS NULL
      AND fulfillment IS NULL AND delivery_address IS NULL AND NOT prepaid AND customer_note IS NULL
      AND contact_name IS NULL AND contact_phone IS NULL
    ELSE terminal_id IS NULL AND seller_id IS NULL AND card_number IS NULL AND code ~ '^F' AND external_id IS NOT NULL
      AND fulfillment IS NOT NULL AND (delivery_address IS NOT NULL) = (fulfillment = 'delivery')
  END
);
CREATE UNIQUE INDEX quote_external_key ON quote (economic_group_id, source, external_id) WHERE external_id IS NOT NULL AND deleted_at IS NULL;
CREATE UNIQUE INDEX quote_flow_number_key ON quote (branch_id, number) WHERE source = 'flow' AND deleted_at IS NULL;

DROP TRIGGER block_immutable_columns ON quote;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON quote
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'number', 'code', 'seller_id', 'customer_id', 'card_number',
    'quoted_at', 'expires_at', 'subtotal', 'discount_total', 'total', 'source', 'external_id', 'fulfillment',
    'delivery_address', 'prepaid', 'customer_note', 'contact_name', 'contact_phone'
  );

-- As views com SELECT * congelam as colunas: recria para mostrar as novas.
CREATE OR REPLACE VIEW v_quote WITH (security_invoker = true) AS SELECT * FROM quote WHERE deleted_at IS NULL;

-- Só a rotina do Flow (na API, sem usuário) cria e cancela os orçamentos do Flow.
CREATE FUNCTION app.require_flow_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'flow' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina do Flow chamada fora dela.';
  END IF;
END;
$$;

-- Pedido do Flow para a filial: vira orçamento aberto. Já recebido (mesmo número no Flow): devolve o
-- que existe, sem mexer. Produto pelo código de barras ou pelo código do produto, só os que o caixa da
-- loja tem; preço da loja, e o preço do Flow, se menor, entra como desconto. O cliente é achado pelo
-- CPF/CNPJ; sem cadastro, entra com o nome, o telefone e o e-mail do pedido (documento inválido: o
-- orçamento fica sem cliente, só com o contato).
CREATE FUNCTION app.flow_create_quote(p_branch_id uuid, p_order jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  quantity_format constant text := '^\d{1,9}(\.\d{1,3})?$';
  branch_row public.branch;
  group_id uuid;
  order_id text := p_order ->> 'id';
  existing public.quote;
  new_quote_id uuid := pg_catalog.uuidv7();
  next_number bigint;
  quote_at timestamptz := pg_catalog.now();
  expiry timestamptz;
  item jsonb;
  line integer := 0;
  found_product uuid;
  price numeric;
  line_gross numeric;
  line_discount numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  buyer_document text;
  buyer uuid;
  buyer_phone text := app.clean_digits(p_order -> 'customer' ->> 'phone');
  lines jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT b.* INTO branch_row FROM public.branch b WHERE b.id = p_branch_id AND b.deleted_at IS NULL;
  SELECT c.economic_group_id INTO group_id FROM public.company c WHERE c.id = branch_row.company_id;
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Filial do pedido do Flow.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_order) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_order -> 'id') IS DISTINCT FROM 'string'
     OR (p_order ->> 'fulfillment') IS DISTINCT FROM 'pickup' AND (p_order ->> 'fulfillment') IS DISTINCT FROM 'delivery'
     OR (p_order ? 'prepaid' AND pg_catalog.jsonb_typeof(p_order -> 'prepaid') <> 'boolean')
     OR pg_catalog.jsonb_typeof(p_order -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_order -> 'items') NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'O pedido do Flow está inconsistente.'
      USING ERRCODE = 'FA662', DETAIL = 'Pedido fora do formato.';
  END IF;

  -- Só um por vez por filial: o número F do orçamento não repete.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('flow_quote:' || p_branch_id::text, 0));
  SELECT q.* INTO existing FROM public.quote q
   WHERE q.economic_group_id = group_id AND q.source = 'flow' AND q.external_id = order_id AND q.deleted_at IS NULL;
  IF existing.id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('id', existing.id, 'code', existing.code, 'created', false);
  END IF;

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_order -> 'items') LOOP
    line := line + 1;
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'quantity') !~ quantity_format OR (item ->> 'quantity')::numeric <= 0
       OR (item ? 'unit_price' AND (item ->> 'unit_price') !~ money)
       OR (item ->> 'barcode' IS NULL AND item ->> 'product_code' IS NULL) THEN
      RAISE EXCEPTION 'O pedido do Flow está inconsistente.'
        USING ERRCODE = 'FA662', DETAIL = pg_catalog.format('Item %s fora do formato.', line);
    END IF;
    found_product := NULL;
    IF item ->> 'barcode' IS NOT NULL THEN
      SELECT pb.product_id INTO found_product FROM public.product_barcode pb JOIN public.product p ON p.id = pb.product_id
       WHERE p.economic_group_id = group_id AND pb.code = item ->> 'barcode' AND pb.deleted_at IS NULL AND p.deleted_at IS NULL
       ORDER BY pb.is_primary DESC, pb.id LIMIT 1;
    END IF;
    IF found_product IS NULL AND (item ->> 'product_code') ~ '^[1-9][0-9]{0,9}$' THEN
      SELECT p.id INTO found_product FROM public.product p
       WHERE p.economic_group_id = group_id AND p.code = (item ->> 'product_code')::bigint AND p.deleted_at IS NULL;
    END IF;
    IF found_product IS NULL OR NOT app.pdv_product_in_scope(found_product, p_branch_id) THEN
      RAISE EXCEPTION 'Um produto do pedido do Flow não é vendido nesta loja.'
        USING ERRCODE = 'FA663', DETAIL = pg_catalog.format('Item %s.', line);
    END IF;
    price := app.effective_price(found_product, p_branch_id);
    IF price IS NULL THEN
      RAISE EXCEPTION 'Um produto do pedido do Flow está sem preço nesta loja.'
        USING ERRCODE = 'FA664', DETAIL = pg_catalog.format('Item %s.', line);
    END IF;
    line_gross := pg_catalog.round((item ->> 'quantity')::numeric * price, 2);
    -- O preço combinado no Flow vale quando é menor que o da loja.
    line_discount := CASE WHEN item ? 'unit_price'
      THEN GREATEST(0, line_gross - pg_catalog.round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2))
      ELSE 0 END;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + line_discount;
    lines := lines || pg_catalog.jsonb_build_object(
      'line', line, 'product_id', found_product, 'quantity', (item ->> 'quantity')::numeric, 'unit_price', price,
      'discount', line_discount, 'total', line_gross - line_discount);
  END LOOP;

  -- Cliente pelo documento; sem cadastro, entra com os dados do pedido.
  buyer_document := app.clean_document(p_order -> 'customer' ->> 'document');
  IF buyer_document IS NOT NULL THEN
    SELECT c.id INTO buyer FROM public.customer c
     WHERE c.economic_group_id = group_id AND c.document = buyer_document AND c.deleted_at IS NULL;
    IF buyer IS NULL AND app.clean_text(p_order -> 'customer' ->> 'name') IS NOT NULL THEN
      BEGIN
        INSERT INTO public.customer (economic_group_id, person_type, document, name, phone, email)
        VALUES (group_id, CASE WHEN pg_catalog.length(buyer_document) = 14 THEN 'company' ELSE 'individual' END, buyer_document,
                app.clean_text(p_order -> 'customer' ->> 'name'), CASE WHEN buyer_phone ~ '^[0-9]{10,11}$' THEN buyer_phone END,
                pg_catalog.lower(app.clean_text(p_order -> 'customer' ->> 'email')))
        RETURNING id INTO buyer;
      EXCEPTION WHEN check_violation THEN
        buyer := NULL;
      END;
    END IF;
  END IF;

  SELECT COALESCE(pg_catalog.max(q.number), 0) + 1 INTO next_number FROM public.quote q
   WHERE q.branch_id = p_branch_id AND q.source = 'flow' AND q.deleted_at IS NULL;
  expiry := (((quote_at AT TIME ZONE 'America/Sao_Paulo')::date + branch_row.quote_validity_days + 1)::timestamp)
            AT TIME ZONE 'America/Sao_Paulo';
  INSERT INTO public.quote (
    id, economic_group_id, branch_id, terminal_id, number, code, seller_id, customer_id, quoted_at, expires_at,
    subtotal, discount_total, total, source, external_id, fulfillment, delivery_address, prepaid, customer_note,
    contact_name, contact_phone
  ) VALUES (
    new_quote_id, group_id, p_branch_id, NULL, next_number, 'F' || pg_catalog.lpad(next_number::text, 6, '0'), NULL, buyer,
    quote_at, expiry, sum_gross, sum_discount, sum_gross - sum_discount, 'flow', order_id, p_order ->> 'fulfillment',
    CASE WHEN p_order ->> 'fulfillment' = 'delivery' THEN app.clean_text(p_order ->> 'delivery_address') END,
    COALESCE((p_order ->> 'prepaid')::boolean, false), app.clean_text(p_order ->> 'note'),
    app.clean_text(p_order -> 'customer' ->> 'name'),
    CASE WHEN buyer_phone ~ '^[0-9]{10,11}$' THEN buyer_phone END
  );
  INSERT INTO public.quote_item (economic_group_id, quote_id, line, product_id, quantity, unit_price, discount, total)
  SELECT group_id, new_quote_id, (value ->> 'line')::smallint, (value ->> 'product_id')::uuid, (value ->> 'quantity')::numeric,
         (value ->> 'unit_price')::numeric, (value ->> 'discount')::numeric, (value ->> 'total')::numeric
    FROM pg_catalog.jsonb_array_elements(lines);
  RETURN pg_catalog.jsonb_build_object('id', new_quote_id, 'code', 'F' || pg_catalog.lpad(next_number::text, 6, '0'), 'created', true);
END;
$$;

-- Pedido cancelado no Flow: o orçamento aberto é cancelado. Devolve como ficou (cancelled, converted,
-- expired...) ou not_found, para a rotina contar ao Flow.
CREATE FUNCTION app.flow_cancel_quote(p_branch_id uuid, p_external_id text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found_quote public.quote;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT q.* INTO found_quote FROM public.quote q
   WHERE q.branch_id = p_branch_id AND q.source = 'flow' AND q.external_id = p_external_id AND q.deleted_at IS NULL
   FOR UPDATE;
  IF found_quote.id IS NULL THEN
    RETURN 'not_found';
  END IF;
  IF app.quote_status_now(found_quote.status, found_quote.expires_at) = 'open' THEN
    UPDATE public.quote SET status = 'cancelled' WHERE id = found_quote.id;
    RETURN 'cancelled';
  END IF;
  RETURN app.quote_status_now(found_quote.status, found_quote.expires_at);
END;
$$;

-- Lista do caixa: o do Flow vem sem vendedor e com o jeito de entregar e pagar.
CREATE OR REPLACE FUNCTION app.pdv_open_quotes() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', q.id, 'code', q.code, 'card_number', q.card_number, 'seller_name', u.name,
             'customer_name', COALESCE(c.name, q.contact_name), 'total', q.total, 'quoted_at', q.quoted_at,
             'expires_at', q.expires_at,
             'item_count', (SELECT pg_catalog.count(*) FROM public.quote_item i WHERE i.quote_id = q.id AND i.deleted_at IS NULL),
             'source', q.source, 'fulfillment', q.fulfillment, 'prepaid', q.prepaid
           ) ORDER BY q.quoted_at DESC, q.id DESC)
      FROM (
        SELECT * FROM public.quote q
         WHERE q.branch_id = terminal_row.branch_id AND q.status = 'open' AND q.expires_at > pg_catalog.now()
           AND q.deleted_at IS NULL
         ORDER BY q.quoted_at DESC LIMIT 200
      ) q
      LEFT JOIN public.user_account u ON u.id = q.seller_id
      LEFT JOIN public.customer c ON c.id = q.customer_id
  ), '[]'::jsonb);
END;
$$;

-- Orçamento para o caixa: também pelo código do Flow (F000123), com a entrega e o pagamento.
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

-- Retaguarda: o orçamento do Flow aparece com a origem, sem terminal nem vendedor.
DROP FUNCTION app.list_quotes(uuid, date, date, text);
CREATE FUNCTION app.list_quotes(p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_status text DEFAULT NULL)
RETURNS TABLE (
  id uuid, code text, branch_id uuid, branch_name text, terminal_name text, seller_name text, customer_name text,
  card_number integer, status text, quoted_at timestamptz, expires_at timestamptz, total numeric, item_count integer,
  sale_id uuid, sale_code text, source text, fulfillment text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT q.id, q.code, q.branch_id, b.name, t.name, u.name, COALESCE(c.name, q.contact_name), q.card_number,
         app.quote_status_now(q.status, q.expires_at), q.quoted_at, q.expires_at, q.total,
         (SELECT pg_catalog.count(*)::integer FROM public.quote_item i WHERE i.quote_id = q.id AND i.deleted_at IS NULL),
         s.id, s.code, q.source, q.fulfillment
    FROM public.quote q
    JOIN public.branch b ON b.id = q.branch_id
    LEFT JOIN public.terminal t ON t.id = q.terminal_id
    LEFT JOIN public.user_account u ON u.id = q.seller_id
    LEFT JOIN public.customer c ON c.id = q.customer_id
    LEFT JOIN public.sale s ON s.id = q.converted_sale_id
   WHERE q.deleted_at IS NULL
     AND q.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', q.branch_id)
     AND (p_branch_id IS NULL OR q.branch_id = p_branch_id)
     AND (p_status IS NULL OR app.quote_status_now(q.status, q.expires_at) = p_status)
     AND (p_from IS NULL OR q.quoted_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR q.quoted_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY q.quoted_at DESC, q.id DESC
   LIMIT 500
$$;

CREATE OR REPLACE FUNCTION app.quote_detail(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', q.id, 'code', q.code, 'branch_name', b.name, 'terminal_name', t.name, 'seller_name', u.name,
    'customer_name', COALESCE(c.name, q.contact_name), 'customer_code', c.code, 'card_number', q.card_number,
    'status', app.quote_status_now(q.status, q.expires_at), 'quoted_at', q.quoted_at, 'expires_at', q.expires_at,
    'subtotal', q.subtotal, 'discount_total', q.discount_total, 'total', q.total,
    'replaced_by_code', (SELECT r.code FROM public.quote r WHERE r.id = q.replaced_by),
    'sale_id', s.id, 'sale_code', s.code,
    'source', q.source, 'external_id', q.external_id, 'fulfillment', q.fulfillment,
    'delivery_address', q.delivery_address, 'prepaid', q.prepaid, 'customer_note', q.customer_note,
    'contact_name', q.contact_name, 'contact_phone', q.contact_phone,
    'items', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'product_name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'discount', i.discount, 'total', i.total,
        'released_by_name', ur.name, 'release_reason', i.release_reason
      ) ORDER BY i.line)
        FROM public.quote_item i
        JOIN public.product p ON p.id = i.product_id
        LEFT JOIN public.user_account ur ON ur.id = i.released_by
       WHERE i.quote_id = q.id AND i.deleted_at IS NULL
    )
  )
    FROM public.quote q
    JOIN public.branch b ON b.id = q.branch_id
    LEFT JOIN public.terminal t ON t.id = q.terminal_id
    LEFT JOIN public.user_account u ON u.id = q.seller_id
    LEFT JOIN public.customer c ON c.id = q.customer_id
    LEFT JOIN public.sale s ON s.id = q.converted_sale_id
   WHERE q.id = p_id AND q.deleted_at IS NULL
     AND q.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', q.branch_id)
$$;

REVOKE ALL ON FUNCTION app.require_flow_worker(), app.flow_create_quote(uuid, jsonb), app.flow_cancel_quote(uuid, text),
  app.list_quotes(uuid, date, date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_create_quote(uuid, jsonb), app.flow_cancel_quote(uuid, text),
  app.list_quotes(uuid, date, date, text) TO farmaerp_app;
