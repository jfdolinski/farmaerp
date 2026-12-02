-- Up Migration

-- Flow: cliente do pedido pelo CPF.
--   * Busca: ao gravar o pedido, o Flow pergunta pelo CPF se a loja já tem o cliente. Achou: devolve o
--     código, o nome, o e-mail, os telefones e os endereços (sem marcar principal), para o cliente
--     conferir ou trocar no Flow. Não achou (ou CPF inválido): null.
--   * Importação: o cliente do pedido é achado pelo CPF (único no grupo); sem cadastro, entra com o
--     nome e o e-mail. O telefone e o endereço do pedido entram nas listas do cliente, sem virar
--     principal e sem repetir o que já existe; os principais da loja não mudam. Dado que o banco
--     recusa fica de fora, e o cliente e o pedido seguem.

-- Cliente do grupo pelo CPF, para o Flow (contrato, seção 4b).
CREATE FUNCTION app.flow_customer_lookup(p_branch_id uuid, p_document text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid;
  found_customer public.customer;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL;
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Filial da busca do Flow.';
  END IF;
  IF p_document IS NULL OR p_document !~ '^[0-9]{11}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'CPF fora do formato.';
  END IF;
  SELECT c.* INTO found_customer FROM public.customer c
   WHERE c.economic_group_id = group_id AND c.document = p_document AND c.deleted_at IS NULL;
  IF found_customer.id IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'code', found_customer.code::text,
    'name', found_customer.name,
    'email', found_customer.email,
    'phones', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('number', p.number, 'label', p.label, 'whatsapp', p.whatsapp)
                                  ORDER BY p.is_primary DESC, p.created_at, p.id)
        FROM public.customer_phone p WHERE p.customer_id = found_customer.id AND p.deleted_at IS NULL), '[]'::jsonb),
    'addresses', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'label', x.label, 'postal_code', x.postal_code, 'street', x.street, 'number', x.street_number,
               'complement', x.complement, 'district', x.district, 'city', x.city, 'state', x.state, 'reference', x.reference)
             ORDER BY x.is_primary DESC, x.created_at, x.id)
        FROM public.customer_address x WHERE x.customer_id = found_customer.id AND x.deleted_at IS NULL), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION app.flow_customer_lookup(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_customer_lookup(uuid, text) TO farmaerp_app;

-- Cliente do pedido do Flow (chamada só pela importação). Sem CPF/CNPJ válido, ou sem cadastro e sem
-- nome: nenhum cliente (o orçamento fica só com o contato). O "code" e o "found" que o Flow manda são
-- só aviso: o CPF é único no grupo e decide sozinho, inclusive no pedido repetido.
CREATE FUNCTION app.flow_order_customer(p_group_id uuid, p_customer jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  doc text;
  buyer_name text;
  buyer_email text;
  buyer_phone text;
  address jsonb;
  a_postal text;
  a_street text;
  a_number text;
  a_complement text;
  a_district text;
  a_city text;
  a_state text;
  buyer uuid;
BEGIN
  IF pg_catalog.jsonb_typeof(p_customer) IS DISTINCT FROM 'object' THEN
    RETURN NULL;
  END IF;
  doc := app.clean_document(p_customer ->> 'document');
  IF doc IS NULL THEN
    RETURN NULL;
  END IF;
  buyer_name := app.clean_text(p_customer ->> 'name');
  buyer_email := pg_catalog.lower(app.clean_text(p_customer ->> 'email'));
  IF buyer_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' OR pg_catalog.length(buyer_email) > 200 THEN
    buyer_email := NULL;
  END IF;
  buyer_phone := app.clean_digits(p_customer ->> 'phone');

  SELECT c.id INTO buyer FROM public.customer c
   WHERE c.economic_group_id = p_group_id AND c.document = doc AND c.deleted_at IS NULL;
  IF buyer IS NULL THEN
    IF buyer_name IS NULL THEN
      RETURN NULL;
    END IF;
    BEGIN
      INSERT INTO public.customer (economic_group_id, person_type, document, name, email)
      VALUES (p_group_id, CASE WHEN pg_catalog.length(doc) = 14 THEN 'company' ELSE 'individual' END, doc, buyer_name, buyer_email)
      RETURNING id INTO buyer;
    EXCEPTION
      WHEN unique_violation THEN
        -- Outro pedido cadastrou o mesmo CPF ao mesmo tempo: usa o dele.
        SELECT c.id INTO buyer FROM public.customer c
         WHERE c.economic_group_id = p_group_id AND c.document = doc AND c.deleted_at IS NULL;
      WHEN check_violation THEN
        -- Cadastro recusado pelo banco: o pedido segue sem cliente, só com o contato.
        buyer := NULL;
    END;
    IF buyer IS NULL THEN
      RETURN NULL;
    END IF;
  END IF;

  -- Telefone do pedido na lista do cliente (já existe: fica como está).
  IF buyer_phone ~ '^[0-9]{10,11}$' THEN
    INSERT INTO public.customer_phone (economic_group_id, customer_id, label, number, whatsapp, is_primary)
    VALUES (p_group_id, buyer, CASE WHEN pg_catalog.length(buyer_phone) = 11 THEN 'mobile' ELSE 'home' END, buyer_phone,
            pg_catalog.length(buyer_phone) = 11, false)
    ON CONFLICT (customer_id, number) WHERE deleted_at IS NULL DO NOTHING;
  END IF;

  -- Endereço do pedido na lista do cliente, como "Casa", se ainda não houver um igual.
  address := p_customer -> 'address';
  IF pg_catalog.jsonb_typeof(address) = 'object' THEN
    a_postal := app.clean_digits(address ->> 'postal_code');
    a_postal := CASE WHEN a_postal ~ '^[0-9]{8}$' THEN a_postal END;
    a_street := app.clean_text(address ->> 'street');
    a_number := app.clean_text(address ->> 'number');
    a_complement := app.clean_text(address ->> 'complement');
    a_district := app.clean_text(address ->> 'district');
    a_city := app.clean_text(address ->> 'city');
    a_state := pg_catalog.upper(app.clean_text(address ->> 'state'));
    IF a_street IS NOT NULL AND a_city IS NOT NULL AND a_state IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.customer_address x
          WHERE x.customer_id = buyer AND x.deleted_at IS NULL
            AND x.postal_code IS NOT DISTINCT FROM a_postal AND x.state = a_state
            AND app.normalize_search(x.street) = app.normalize_search(a_street)
            AND app.normalize_search(x.street_number) = app.normalize_search(a_number)
            AND app.normalize_search(x.complement) = app.normalize_search(a_complement)
            AND app.normalize_search(x.district) = app.normalize_search(a_district)
            AND app.normalize_search(x.city) = app.normalize_search(a_city)) THEN
      BEGIN
        INSERT INTO public.customer_address (economic_group_id, customer_id, label, postal_code, street, street_number, complement,
                                             district, city, city_code, state, is_primary)
        VALUES (p_group_id, buyer, 'home', a_postal, a_street, a_number, a_complement, a_district, a_city,
                (SELECT pc.city_code FROM public.postal_code pc
                  WHERE pc.postal_code = a_postal AND pc.state = a_state AND pc.deleted_at IS NULL),
                a_state, false);
      EXCEPTION WHEN check_violation OR string_data_right_truncation THEN
        -- UF desconhecida, campo longo demais...: o endereço fica de fora.
        NULL;
      END;
    END IF;
  END IF;
  RETURN buyer;
END;
$$;
REVOKE ALL ON FUNCTION app.flow_order_customer(uuid, jsonb) FROM PUBLIC;

-- Pedido do Flow para a filial: vira orçamento aberto (como na 0126). Muda só o cliente, que agora vem
-- de app.flow_order_customer.
CREATE OR REPLACE FUNCTION app.flow_create_quote(p_branch_id uuid, p_order jsonb) RETURNS jsonb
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


  -- Cliente pelo CPF/CNPJ; sem cadastro, entra com os dados do pedido.
  buyer := app.flow_order_customer(group_id, p_order -> 'customer');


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
