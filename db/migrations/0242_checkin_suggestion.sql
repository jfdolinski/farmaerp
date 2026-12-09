-- Up Migration

-- Conferência da entrada: "Conferir pela quantidade da nota" vira "Sugerir quantidades da nota".
--   1. A sugestão só preenche: quem tem a permissão de conferir pela nota recebe as quantidades da
--      nota (em unidades de estoque, com o fracionamento de agora) e a tela põe nos campos da
--      contagem. Nada é gravado.
--   2. O usuário revisa (pode mudar qualquer linha) e clica em Finalizar: a conferência grava o que
--      está nos campos, como uma contagem, marcada como feita pela sugestão da nota (by_invoice).
--      Se alguma linha ficou diferente da nota, segue o fluxo de sempre (recontagem ou aceite).
--   3. Vale para uma nota e para o grupo (a sugestão do grupo vem somada por produto e o banco
--      reparte entre as notas como na contagem do grupo).
-- A conferência direta, sem revisão (submit_purchase_checkin_by_invoice), continua no banco para
-- quem já a usa pela API, mas a retaguarda não a chama mais.

UPDATE permission
   SET name = 'Sugerir na conferência (check-in) as quantidades da nota e finalizar'
 WHERE code = 'purchases.checkin_by_invoice' AND deleted_at IS NULL;

-- Grava a contagem de um grupo de notas, por produto: o contado é repartido entre as notas na ordem
-- do número e a falta ou a sobra fica na última nota do produto. Usada pela contagem do grupo e pela
-- finalização da sugestão.
CREATE FUNCTION app.record_purchase_checkin_group(p_invoices public.purchase_invoice[], p_counts jsonb, p_by_invoice boolean)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT (g).id FROM pg_catalog.unnest(p_invoices) AS g);
  ref uuid := uuidv7();
  v public.purchase_invoice;
  v_products integer;
BEGIN
  IF p_counts IS NULL OR pg_catalog.jsonb_typeof(p_counts) <> 'array' THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Lista da contagem do grupo.';
  END IF;
  SELECT pg_catalog.count(DISTINCT x.product_id) INTO v_products FROM app.purchase_checkin_group_items(ids) x;
  IF pg_catalog.jsonb_array_length(p_counts) <> v_products
     OR (SELECT pg_catalog.count(DISTINCT e ->> 'product_id') FROM pg_catalog.jsonb_array_elements(p_counts) e) <> v_products
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_counts) e
        WHERE NOT EXISTS (SELECT 1 FROM app.purchase_checkin_group_items(ids) x WHERE x.product_id::text = e ->> 'product_id')
           OR pg_catalog.jsonb_typeof(e -> 'stock_quantity') IS DISTINCT FROM 'number'
           OR (e ->> 'stock_quantity')::numeric < 0 OR (e ->> 'stock_quantity')::numeric > 99999999
           OR (e ->> 'stock_quantity')::numeric <> pg_catalog.round((e ->> 'stock_quantity')::numeric, 3))
  THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Produtos ou quantidades da contagem do grupo.';
  END IF;
  FOREACH v IN ARRAY p_invoices LOOP
    PERFORM app.record_purchase_checkin(v, (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_id', x.item_id,
               'stock_quantity', CASE WHEN x.is_last THEN GREATEST(c.counted - x.expected_before, 0)
                                      ELSE LEAST(GREATEST(c.counted - x.expected_before, 0), x.expected) END))
        FROM app.purchase_checkin_group_items(ids) x
        JOIN (SELECT e ->> 'product_id' AS product_id, (e ->> 'stock_quantity')::numeric AS counted
                FROM pg_catalog.jsonb_array_elements(p_counts) e) c ON c.product_id = x.product_id::text
       WHERE x.invoice_id = v.id), p_by_invoice, ref);
  END LOOP;
  RETURN app.purchase_checkin_group_result(ids, ref);
END;
$$;

CREATE OR REPLACE FUNCTION app.submit_purchase_checkin_group(p_invoice_ids uuid[], p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN app.record_purchase_checkin_group(
    ARRAY(SELECT g FROM app.purchase_checkin_group_invoices(p_invoice_ids, true, 'purchases.checkin') AS g), p_counts, false);
END;
$$;

-- A nota de uma sugestão ou finalização de uma nota só: da rede de quem pede, com a permissão de
-- conferir pela nota, pronta para a conferência e sem conferência terminada.
CREATE FUNCTION app.purchase_checkin_suggestion_invoice(p_invoice_id uuid, p_lock boolean) RETURNS public.purchase_invoice
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v public.purchase_invoice;
  v_blocker text;
BEGIN
  IF p_lock THEN
    v := app.lock_purchase_invoice(p_invoice_id);
  ELSE
    SELECT * INTO v FROM public.purchase_invoice i
     WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
        USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
    END IF;
  END IF;
  PERFORM app.require_purchase_permission('purchases.checkin_by_invoice', v.branch_id);
  v_blocker := app.purchase_checkin_blocker(v);
  IF v_blocker IS NOT NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = v_blocker;
  END IF;
  IF EXISTS (SELECT 1 FROM public.purchase_checkin k
              WHERE k.invoice_id = v.id AND k.deleted_at IS NULL AND k.status IN ('done', 'accepted')) THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = 'Conferência terminada.';
  END IF;
  RETURN v;
END;
$$;

-- Sugestão: as quantidades da nota em unidades de estoque, para a tela preencher os campos. Uma
-- nota: por item ({id: item}); grupo: somadas por produto ({id: produto}). Não grava nada.
CREATE FUNCTION app.purchase_checkin_suggestion(p_invoice_ids uuid[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(p_invoice_ids) AS x WHERE x IS NOT NULL ORDER BY x);
  v public.purchase_invoice;
BEGIN
  IF COALESCE(pg_catalog.cardinality(ids), 0) = 1 THEN
    v := app.purchase_checkin_suggestion_invoice(ids[1], false);
    RETURN pg_catalog.jsonb_build_object('lines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.item_id, 'stock_quantity', x.expected) ORDER BY x.item_id)
        FROM app.purchase_checkin_group_items(ARRAY[v.id]) x), '[]'::jsonb));
  END IF;
  ids := ARRAY(SELECT (g).id FROM app.purchase_checkin_group_invoices(ids, false, 'purchases.checkin_by_invoice') AS g);
  RETURN pg_catalog.jsonb_build_object('lines', COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.product_id, 'stock_quantity', s.total) ORDER BY s.product_id)
      FROM (SELECT x.product_id, pg_catalog.sum(x.expected) AS total
              FROM app.purchase_checkin_group_items(ids) x GROUP BY x.product_id) s), '[]'::jsonb));
END;
$$;

-- Finalizar depois da sugestão: grava o que está nos campos (revisado pelo usuário), marcado como
-- conferência pela nota. Uma nota: contagem por item ({item_id, stock_quantity}), devolve o
-- resultado da contagem; grupo: por produto ({product_id, stock_quantity}), devolve o do grupo.
CREATE FUNCTION app.submit_purchase_checkin_suggested(p_invoice_ids uuid[], p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(p_invoice_ids) AS x WHERE x IS NOT NULL ORDER BY x);
BEGIN
  IF COALESCE(pg_catalog.cardinality(ids), 0) = 1 THEN
    RETURN app.record_purchase_checkin(app.purchase_checkin_suggestion_invoice(ids[1], true), p_counts, true, NULL);
  END IF;
  RETURN app.record_purchase_checkin_group(
    ARRAY(SELECT g FROM app.purchase_checkin_group_invoices(ids, true, 'purchases.checkin_by_invoice') AS g), p_counts, true);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_checkin_suggestion(uuid[]) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.submit_purchase_checkin_suggested(uuid[], jsonb) TO farmaerp_app;
