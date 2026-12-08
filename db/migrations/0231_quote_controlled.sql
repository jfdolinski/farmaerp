-- Up Migration

-- Controlado no orçamento: a receita (e o lote) é lançada ao finalizar o orçamento, sobe com o item
-- e desce para o caixa, que não pede de novo enquanto ela valer (receita no prazo e lote com saldo).
-- A receita tem dados pessoais: fica no item, protegida pela mesma RLS, e nunca vai para o log.

ALTER TABLE quote_item
  ADD COLUMN batch_id uuid REFERENCES product_batch (id),
  ADD COLUMN controlled jsonb CONSTRAINT quote_item_controlled_check CHECK (
    controlled IS NULL OR pg_catalog.jsonb_typeof(controlled) = 'object'
  );
CREATE INDEX quote_item_batch_idx ON quote_item (batch_id);

CREATE OR REPLACE FUNCTION app.sync_apply_quote(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_v7 constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  quote_id uuid;
  quote_at timestamptz;
  seller uuid;
  buyer uuid;
  card integer;
  item jsonb;
  line_gross numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  sum_items numeric := 0;
  lines integer[] := '{}';
  terminal_number smallint;
  validity smallint;
  expiry timestamptz;
  newer uuid;
BEGIN
  IF (p_payload ->> 'id') !~ uuid_v7
     OR (p_payload ->> 'number') !~ '^[1-9][0-9]{0,8}$'
     OR (p_payload ->> 'seller_id') IS NULL OR (p_payload ->> 'seller_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload -> 'card_number' IS NOT NULL AND p_payload -> 'card_number' <> 'null'::jsonb
         AND (pg_catalog.jsonb_typeof(p_payload -> 'card_number') <> 'number' OR (p_payload ->> 'card_number') !~ '^[1-9][0-9]{0,3}$'))
     OR (p_payload ->> 'quoted_at') IS NULL
     OR (p_payload ->> 'quoted_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'items') NOT BETWEEN 1 AND 999
     OR (p_payload ->> 'subtotal') !~ money OR (p_payload ->> 'discount_total') !~ money
     OR (p_payload ->> 'total') !~ money THEN
    RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA883', DETAIL = 'Orçamento fora do formato.';
  END IF;
  quote_id := (p_payload ->> 'id')::uuid;
  seller := (p_payload ->> 'seller_id')::uuid;
  buyer := (p_payload ->> 'customer_id')::uuid;
  card := (p_payload ->> 'card_number')::integer;
  BEGIN
    quote_at := (p_payload ->> 'quoted_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA883', DETAIL = 'Data do orçamento impossível.';
  END;
  IF EXISTS (SELECT 1 FROM public.quote q WHERE q.id = quote_id)
     OR EXISTS (
       SELECT 1 FROM public.quote q
        WHERE q.terminal_id = p_terminal.id AND q.number = (p_payload ->> 'number')::bigint AND q.deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA883', DETAIL = pg_catalog.format('Orçamento %s, número %s, repetido.', quote_id, p_payload ->> 'number');
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = seller AND u.economic_group_id = p_group_id)
     OR (buyer IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = buyer AND c.economic_group_id = p_group_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Vendedor ou cliente fora do grupo.';
  END IF;

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'id') !~ uuid_v7 OR (item ->> 'product_id') !~ uuid_any
       OR (item ->> 'line') !~ '^[1-9][0-9]{0,2}$'
       OR (item ->> 'quantity') !~ '^\d{1,9}(\.\d{1,3})?$' OR (item ->> 'quantity')::numeric <= 0
       OR (item ->> 'unit_price') !~ money OR (item ->> 'discount') !~ money OR (item ->> 'total') !~ money
       OR (item -> 'release' IS NOT NULL AND item -> 'release' <> 'null'::jsonb AND (
            pg_catalog.jsonb_typeof(item -> 'release') <> 'object'
            OR (item -> 'release' ->> 'supervisor_id') !~ uuid_any
            OR pg_catalog.btrim(COALESCE(item -> 'release' ->> 'reason', '')) = ''
          ))
       OR (item -> 'zero_stock_release' IS NOT NULL AND item -> 'zero_stock_release' <> 'null'::jsonb AND (
            pg_catalog.jsonb_typeof(item -> 'zero_stock_release') <> 'object'
            OR item -> 'zero_stock_release' ->> 'supervisor_id' IS NULL
            OR (item -> 'zero_stock_release' ->> 'supervisor_id') !~ uuid_any
            OR (item -> 'zero_stock_release' ->> 'stock') !~ '^-?\d{1,9}(\.\d{1,3})?$'
          ))
       -- Receita do controlado lançada no orçamento (o caixa reaproveita): mesmo formato da venda.
       OR (item ->> 'batch_id') !~ uuid_any
       OR (item -> 'controlled' IS NOT NULL AND item -> 'controlled' <> 'null'::jsonb AND (
            pg_catalog.jsonb_typeof(item -> 'controlled') <> 'object'
            OR (item -> 'controlled' ->> 'id') !~ uuid_v7
            OR (item -> 'controlled' ->> 'pharmacist_id') IS NULL
            OR (item -> 'controlled' ->> 'pharmacist_id') !~ uuid_any
            OR (item -> 'controlled' ->> 'status') IS NULL
            OR (item -> 'controlled' ->> 'status') NOT IN ('complete', 'pending')
            OR ((item -> 'controlled' ->> 'status') = 'complete' AND (item ->> 'batch_id') IS NULL)
          )) THEN
      RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
        USING ERRCODE = 'FA883', DETAIL = 'Item do orçamento fora do formato.';
    END IF;
    IF (item ->> 'line')::integer = ANY (lines) THEN
      RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
        USING ERRCODE = 'FA883', DETAIL = 'Linha repetida.';
    END IF;
    lines := lines || (item ->> 'line')::integer;
    IF NOT EXISTS (
         SELECT 1 FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid AND p.economic_group_id = p_group_id
       )
       OR (item -> 'release' ->> 'supervisor_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u
          WHERE u.id = (item -> 'release' ->> 'supervisor_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u
          WHERE u.id = (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item -> 'controlled' ->> 'pharmacist_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u
          WHERE u.id = (item -> 'controlled' ->> 'pharmacist_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item ->> 'batch_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_batch pb
          WHERE pb.id = (item ->> 'batch_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Produto, supervisor, farmacêutico ou lote fora do grupo.';
    END IF;
    line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
    IF (item ->> 'discount')::numeric > line_gross
       OR (item ->> 'total')::numeric <> line_gross - (item ->> 'discount')::numeric THEN
      RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
        USING ERRCODE = 'FA883', DETAIL = pg_catalog.format('Contas do item da linha %s.', item ->> 'line');
    END IF;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + (item ->> 'discount')::numeric;
    sum_items := sum_items + (item ->> 'total')::numeric;
  END LOOP;
  IF sum_gross <> (p_payload ->> 'subtotal')::numeric OR sum_discount <> (p_payload ->> 'discount_total')::numeric
     OR sum_items <> (p_payload ->> 'total')::numeric THEN
    RAISE EXCEPTION 'O orçamento enviado pelo terminal está inconsistente.'
      USING ERRCODE = 'FA883', DETAIL = 'Totais do orçamento não fecham.';
  END IF;

  -- Validade: até o fim do dia da loja, mais os dias da filial.
  SELECT b.quote_validity_days INTO validity FROM public.branch b WHERE b.id = p_terminal.branch_id;
  expiry := (((quote_at AT TIME ZONE 'America/Sao_Paulo')::date + validity + 1)::timestamp) AT TIME ZONE 'America/Sao_Paulo';

  -- Plaquinha: se já há orçamento aberto mais novo com ela, este chega substituído; senão, ele
  -- substitui os abertos mais antigos (ou os marca vencidos).
  IF card IS NOT NULL THEN
    SELECT q.id INTO newer FROM public.quote q
     WHERE q.branch_id = p_terminal.branch_id AND q.card_number = card AND q.status = 'open' AND q.deleted_at IS NULL
       AND q.quoted_at > quote_at;
    IF newer IS NULL THEN
      UPDATE public.quote q
         SET status = CASE WHEN q.expires_at <= quote_at THEN 'expired' ELSE 'replaced' END,
             replaced_by = CASE WHEN q.expires_at <= quote_at THEN NULL ELSE quote_id END
       WHERE q.branch_id = p_terminal.branch_id AND q.card_number = card AND q.status = 'open' AND q.deleted_at IS NULL;
    END IF;
  END IF;

  SELECT t.number INTO terminal_number FROM public.terminal t WHERE t.id = p_terminal.id;
  INSERT INTO public.quote (
    id, economic_group_id, branch_id, terminal_id, number, code, seller_id, customer_id, card_number, status,
    quoted_at, expires_at, subtotal, discount_total, total, replaced_by
  ) VALUES (
    quote_id, p_group_id, p_terminal.branch_id, p_terminal.id, (p_payload ->> 'number')::bigint,
    'O' || terminal_number || '-' || pg_catalog.lpad(p_payload ->> 'number', 6, '0'),
    seller, buyer, card, CASE WHEN newer IS NULL THEN 'open' ELSE 'replaced' END,
    quote_at, expiry, sum_gross, sum_discount, sum_items, newer
  );
  INSERT INTO public.quote_item (
    id, economic_group_id, quote_id, line, product_id, quantity, unit_price, discount, total, released_by, release_reason,
    stock_released_by, stock_release_balance, batch_id, controlled
  )
  SELECT (value ->> 'id')::uuid, p_group_id, quote_id, (value ->> 'line')::smallint, (value ->> 'product_id')::uuid,
         (value ->> 'quantity')::numeric, (value ->> 'unit_price')::numeric, (value ->> 'discount')::numeric,
         (value ->> 'total')::numeric, (value -> 'release' ->> 'supervisor_id')::uuid,
         NULLIF(pg_catalog.btrim(value -> 'release' ->> 'reason'), ''),
         (value -> 'zero_stock_release' ->> 'supervisor_id')::uuid, (value -> 'zero_stock_release' ->> 'stock')::numeric,
         (value ->> 'batch_id')::uuid, NULLIF(value -> 'controlled', 'null'::jsonb)
    FROM pg_catalog.jsonb_array_elements(p_payload -> 'items');
END;
$$;

-- O caixa recebe a receita e o lote do orçamento. Na separação (pedido de canal) não há receita:
-- o caixa pede.
CREATE OR REPLACE FUNCTION app.quote_effective_items(p_quote_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN s.id IS NOT NULL THEN (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'line', i.line, 'product_id', i.product_id, 'quantity', i.quantity, 'unit_price', i.unit_price,
      'discount', i.discount, 'total', i.total, 'release', NULL, 'zero_stock_release', NULL
    ) ORDER BY i.line)
      FROM public.quote_separation_item i WHERE i.proposal_id = s.proposal_id AND i.deleted_at IS NULL
  ) ELSE (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'line', i.line, 'product_id', i.product_id, 'quantity', i.quantity, 'unit_price', i.unit_price,
      'discount', i.discount, 'total', i.total,
      'release', CASE WHEN i.released_by IS NULL THEN NULL
                      ELSE pg_catalog.jsonb_build_object('supervisor_id', i.released_by, 'reason', i.release_reason) END,
      'zero_stock_release', CASE WHEN i.stock_released_by IS NULL THEN NULL
                                 ELSE pg_catalog.jsonb_build_object('supervisor_id', i.stock_released_by, 'stock', i.stock_release_balance) END,
      'batch_id', i.batch_id,
      'controlled', i.controlled
    ) ORDER BY i.line)
      FROM public.quote_item i WHERE i.quote_id = p_quote_id AND i.deleted_at IS NULL
  ) END
    FROM (SELECT 1) one
    LEFT JOIN public.quote_separation s ON s.quote_id = p_quote_id AND s.status = 'ready' AND s.deleted_at IS NULL
$$;
