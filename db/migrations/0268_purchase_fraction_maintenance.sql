-- Up Migration

-- Manutenção de notas de compra: tela própria na retaguarda, só para consulta, em que o único dado
-- que muda é o fracionamento dos itens da nota lançada. Vários itens são salvos de uma vez, com um
-- motivo só, e tudo ou nada: cada item passa pela troca de fracionamento que já existe (0076), que
-- acerta o estoque nos mesmos lotes, o custo da entrada, o custo médio e o vínculo com o fornecedor.

-- Lista das notas lançadas, com os filtros da tela. Período pela data de emissão (dia de São Paulo);
-- fornecedor pelo nome ou pelo CNPJ; número exato. Quem vê é o RLS das views (compras da filial).
CREATE FUNCTION app.list_posted_purchase_invoices(
  p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_supplier text DEFAULT NULL,
  p_number bigint DEFAULT NULL, p_limit integer DEFAULT 500
)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, supplier_id uuid, supplier_name text, emitter_cnpj text, series integer,
  number bigint, issued_at timestamptz, invoice_total numeric, item_count bigint, posted_at timestamptz,
  has_return boolean
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT i.id, i.branch_id, b.name, i.supplier_id, COALESCE(s.trade_name, s.legal_name, i.emitter_name), i.emitter_cnpj,
         i.series, i.number, i.issued_at, i.invoice_total,
         (SELECT pg_catalog.count(*) FROM public.v_purchase_invoice_item it WHERE it.invoice_id = i.id),
         (SELECT pg_catalog.max(e.created_at) FROM public.v_purchase_invoice_event e WHERE e.invoice_id = i.id AND e.kind = 'posted'),
         EXISTS (SELECT 1 FROM public.v_purchase_return r WHERE r.invoice_id = i.id)
    FROM public.v_purchase_invoice i
    JOIN public.branch b ON b.id = i.branch_id
    LEFT JOIN public.supplier s ON s.id = i.supplier_id
   WHERE i.status = 'posted'
     AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
     AND (p_from IS NULL OR i.issued_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR i.issued_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_number IS NULL OR i.number = p_number)
     AND (NULLIF(pg_catalog.btrim(p_supplier), '') IS NULL
          OR COALESCE(s.trade_name, '') || ' ' || COALESCE(s.legal_name, '') || ' ' || i.emitter_name
             ILIKE '%' || pg_catalog.btrim(p_supplier) || '%'
          OR (pg_catalog.regexp_replace(p_supplier, '\D', '', 'g') <> ''
              AND i.emitter_cnpj LIKE '%' || pg_catalog.regexp_replace(p_supplier, '\D', '', 'g') || '%'))
   ORDER BY i.issued_at DESC, i.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 500)
$$;

-- Novo fracionamento de vários itens da nota lançada, numa transação só. A lista vem como
-- [{"itemId": ..., "fraction": ...}]; tudo é conferido antes da primeira alteração. Item com o mesmo
-- fracionamento de hoje fica como está; se nenhum mudou, nada é feito. Devolve quantos itens mudaram.
CREATE FUNCTION app.change_purchase_item_fractions(p_invoice_id uuid, p_items jsonb, p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  clean_reason text := app.require_reason(p_reason);
  line jsonb;
  item public.purchase_invoice_item;
  wanted_id uuid;
  wanted_fraction numeric;
  entered numeric;
  ids uuid[] := '{}';
  fractions numeric[] := '{}';
  seen uuid[] := '{}';
  idx integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', target.branch_id);
  IF target.status <> 'posted' THEN
    RAISE EXCEPTION 'Esta nota não está lançada.'
      USING ERRCODE = 'FA939', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', target.id, target.status);
  END IF;
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_items) = 0
     OR pg_catalog.jsonb_array_length(p_items) > 500 THEN
    RAISE EXCEPTION 'Os dados da nota são inválidos.' USING ERRCODE = 'FA931', DETAIL = 'Fracionamento sem itens.';
  END IF;

  -- Primeiro confere tudo: formato, item repetido, item de outra nota.
  FOR line IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) AS value LOOP
    IF pg_catalog.jsonb_typeof(line) IS DISTINCT FROM 'object'
       OR pg_catalog.jsonb_typeof(line -> 'itemId') IS DISTINCT FROM 'string'
       OR (line ->> 'itemId') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR pg_catalog.jsonb_typeof(line -> 'fraction') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.' USING ERRCODE = 'FA931', DETAIL = 'Item do fracionamento fora do formato.';
    END IF;
    wanted_id := (line ->> 'itemId')::uuid;
    IF wanted_id = ANY (seen) THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s repetido no fracionamento.', wanted_id);
    END IF;
    seen := seen || wanted_id;
    SELECT * INTO item FROM public.purchase_invoice_item it
     WHERE it.id = wanted_id AND it.invoice_id = target.id AND it.deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Item %s fora da nota %s.', wanted_id, target.id);
    END IF;
    wanted_fraction := (line ->> 'fraction')::numeric;
    IF wanted_fraction <= 0 OR wanted_fraction >= 10000000 OR wanted_fraction <> pg_catalog.round(wanted_fraction, 3) THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s, fracionamento %s.', item.item_number, wanted_fraction);
    END IF;
    -- O que o item pôs no estoque hoje (a entrada em vigor); a mesma quantidade não é alteração.
    SELECT c.entry_quantity INTO entered FROM public.product_cost c
     WHERE c.purchase_invoice_item_id = item.id AND c.reversal_of IS NULL AND c.deleted_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
     ORDER BY c.id DESC
     LIMIT 1;
    IF entered IS NOT NULL AND pg_catalog.round(item.quantity * wanted_fraction, 3) = entered THEN
      CONTINUE;
    END IF;
    ids := ids || item.id;
    fractions := fractions || wanted_fraction;
  END LOOP;

  IF pg_catalog.cardinality(ids) = 0 THEN
    RAISE EXCEPTION 'O fracionamento informado é igual ao que já está na nota.'
      USING ERRCODE = 'FA765', DETAIL = pg_catalog.format('purchase_invoice %s sem alteração.', target.id);
  END IF;

  -- Depois altera, na ordem dos itens da nota. Um erro em qualquer item desfaz todos.
  FOR idx IN
    SELECT o.n FROM pg_catalog.generate_subscripts(ids, 1) AS o(n)
      JOIN public.purchase_invoice_item it ON it.id = ids[o.n]
     ORDER BY it.item_number, it.id
  LOOP
    PERFORM app.change_purchase_item_fraction(ids[idx], fractions[idx], clean_reason);
  END LOOP;
  RETURN pg_catalog.cardinality(ids);
END;
$$;

REVOKE ALL ON FUNCTION app.list_posted_purchase_invoices(uuid, date, date, text, bigint, integer),
  app.change_purchase_item_fractions(uuid, jsonb, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.list_posted_purchase_invoices(uuid, date, date, text, bigint, integer),
  app.change_purchase_item_fractions(uuid, jsonb, text) TO farmaerp_app;
