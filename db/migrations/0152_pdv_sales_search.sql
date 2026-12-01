-- Up Migration

-- Consulta de vendas no PDV (só com internet): as vendas e os orçamentos da filial do caixa num
-- período, com filtro de tipo (NFC-e, NF-e, orçamento) e de situação (autorizada, cancelada,
-- devolvida), e o detalhe de uma delas (itens com o lote, pagamentos, nota e devoluções). Quem
-- consulta precisa da permissão nova (só o Administrador, de início; os outros perfis em /perfis),
-- conferida no caixa e aqui. Cancelar e reimprimir continuam no caixa, só para as vendas dele.

INSERT INTO permission (code, module, name) VALUES ('pdv.sales_search', 'Vendas', 'Consultar vendas no PDV');

-- Quem está no caixa tem a permissão na filial (a função já exige usuário ativo e do grupo da filial).
CREATE FUNCTION app.require_sales_search_user(p_terminal public.terminal, p_user_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.user_has_permission(p_user_id, 'pdv.sales_search', p_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Consulta de vendas no caixa sem pdv.sales_search.';
  END IF;
END;
$$;

-- Situação da venda na consulta: cancelada (a nota foi cancelada, com a venda desfeita ou não),
-- devolvida (no todo ou em parte) ou a da nota.
CREATE FUNCTION app.sale_search_status(p_sale public.sale) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_sale.fiscal_status = 'canceled' THEN 'canceled'
    WHEN EXISTS (SELECT 1 FROM public.sale_return r WHERE r.sale_id = p_sale.id AND r.deleted_at IS NULL) THEN 'returned'
    ELSE p_sale.fiscal_status
  END
$$;

-- Nota da venda (uma viva por venda).
CREATE FUNCTION app.sale_main_document(p_sale_id uuid) RETURNS public.fiscal_document
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT d.* FROM public.fiscal_document d
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL
$$;

-- Lista da consulta. Filtro: {from, to, types: [nfce|nfe|quote], statuses: [authorized|canceled|returned]};
-- lista vazia é "todos"; limit opcional (1 a 300, padrão 300). Até 31 dias, as mais recentes primeiro
-- (truncated avisa que há mais).
CREATE FUNCTION app.pdv_sales_search(p_user_id uuid, p_filter jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_from timestamptz;
  v_to timestamptz;
  v_types text[];
  v_statuses text[];
  v_rows jsonb;
  v_limit integer;
BEGIN
  PERFORM app.require_sales_search_user(v_terminal, p_user_id);
  BEGIN
    v_from := (p_filter ->> 'from')::timestamptz;
    v_to := (p_filter ->> 'to')::timestamptz;
    v_types := ARRAY(SELECT pg_catalog.jsonb_array_elements_text(COALESCE(p_filter -> 'types', '[]'::jsonb)));
    v_statuses := ARRAY(SELECT pg_catalog.jsonb_array_elements_text(COALESCE(p_filter -> 'statuses', '[]'::jsonb)));
    v_limit := COALESCE((p_filter ->> 'limit')::integer, 300);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'O período da consulta de vendas não é válido.' USING ERRCODE = 'FA709', DETAIL = 'Filtro ilegível.';
  END;
  IF v_from IS NULL OR v_to IS NULL OR v_to <= v_from OR v_to - v_from > interval '31 days' OR v_limit NOT BETWEEN 1 AND 300
     OR NOT v_types <@ ARRAY['nfce', 'nfe', 'quote'] OR NOT v_statuses <@ ARRAY['authorized', 'canceled', 'returned'] THEN
    RAISE EXCEPTION 'O período da consulta de vendas não é válido.'
      USING ERRCODE = 'FA709', DETAIL = pg_catalog.format('%s a %s; tipos %s; situações %s.', v_from, v_to, v_types, v_statuses);
  END IF;

  WITH sales AS (
    SELECT s.*, app.sale_search_status(s) AS search_status,
           CASE s.fiscal_model WHEN '55' THEN 'nfe' ELSE 'nfce' END AS search_type
      FROM public.sale s
     WHERE s.branch_id = v_terminal.branch_id AND s.sold_at >= v_from AND s.sold_at < v_to
       AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
  ), found AS (
    SELECT 'sale' AS kind, s.id, s.search_type AS type, s.code, s.sold_at AS at, s.terminal_id, s.customer_id, s.seller_id,
           s.sold_by AS operator_id, s.total, s.search_status AS status
      FROM sales s
     WHERE (pg_catalog.cardinality(v_types) = 0 OR s.search_type = ANY (v_types))
       AND (pg_catalog.cardinality(v_statuses) = 0 OR s.search_status = ANY (v_statuses))
    UNION ALL
    SELECT 'quote', q.id, 'quote', q.code, q.quoted_at, q.terminal_id, q.customer_id, q.seller_id, NULL::uuid, q.total, q.status
      FROM public.quote q
     WHERE q.branch_id = v_terminal.branch_id AND q.quoted_at >= v_from AND q.quoted_at < v_to AND q.deleted_at IS NULL
       AND (pg_catalog.cardinality(v_types) = 0 OR 'quote' = ANY (v_types))
  ), page AS (
    SELECT * FROM found ORDER BY at DESC, id DESC LIMIT v_limit + 1
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'kind', f.kind, 'id', f.id, 'type', f.type, 'code', f.code, 'at', f.at, 'status', f.status, 'total', f.total,
           'mine', f.terminal_id = v_terminal.id, 'terminal', t.name,
           'customer_name', c.name, 'seller_name', seller.name, 'operator_name', operator.name,
           'payments', (SELECT pg_catalog.jsonb_agg(DISTINCT p.method) FROM public.sale_payment p
                         WHERE f.kind = 'sale' AND p.sale_id = f.id AND p.deleted_at IS NULL),
           'series', d.series, 'number', d.number, 'document_status', d.status, 'simulated', COALESCE(d.simulated, false)
         ) ORDER BY f.at DESC, f.id DESC), '[]'::jsonb)
    INTO v_rows
    FROM page f
    LEFT JOIN public.terminal t ON t.id = f.terminal_id
    LEFT JOIN public.customer c ON c.id = f.customer_id
    LEFT JOIN public.user_account seller ON seller.id = f.seller_id
    LEFT JOIN public.user_account operator ON operator.id = f.operator_id
    LEFT JOIN LATERAL (SELECT * FROM app.sale_main_document(f.id) x WHERE f.kind = 'sale') d ON true;

  RETURN pg_catalog.jsonb_build_object(
    'rows', CASE WHEN pg_catalog.jsonb_array_length(v_rows) > v_limit THEN v_rows - v_limit ELSE v_rows END,
    'truncated', pg_catalog.jsonb_array_length(v_rows) > v_limit
  );
END;
$$;

-- Detalhe da venda ou do orçamento da filial: itens (com o lote, quando há), pagamentos, nota e
-- devoluções. p_kind: sale | quote.
CREATE FUNCTION app.pdv_sale_search_detail(p_user_id uuid, p_kind text, p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_sale public.sale;
  v_quote public.quote;
  v_doc public.fiscal_document;
BEGIN
  PERFORM app.require_sales_search_user(v_terminal, p_user_id);
  IF p_kind = 'sale' THEN
    SELECT * INTO v_sale FROM public.sale s
     WHERE s.id = p_id AND s.branch_id = v_terminal.branch_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL);
  ELSIF p_kind = 'quote' THEN
    SELECT * INTO v_quote FROM public.quote q WHERE q.id = p_id AND q.branch_id = v_terminal.branch_id AND q.deleted_at IS NULL;
  END IF;
  IF v_sale.id IS NULL AND v_quote.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s %s.', p_kind, p_id);
  END IF;

  IF v_quote.id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'kind', 'quote', 'id', v_quote.id, 'code', v_quote.code, 'at', v_quote.quoted_at, 'status', v_quote.status,
      'expires_at', v_quote.expires_at, 'mine', v_quote.terminal_id = v_terminal.id,
      'subtotal', v_quote.subtotal, 'discount_total', v_quote.discount_total, 'total', v_quote.total,
      'customer_name', (SELECT c.name FROM public.customer c WHERE c.id = v_quote.customer_id),
      'seller_name', (SELECT u.name FROM public.user_account u WHERE u.id = v_quote.seller_id),
      'converted_sale_code', (SELECT s.code FROM public.sale s WHERE s.id = v_quote.converted_sale_id),
      'items', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
          'id', i.id, 'line', i.line, 'product_code', p.code, 'product_name', p.display_name,
          'quantity', i.quantity, 'unit_price', i.unit_price, 'discount', i.discount, 'total', i.total,
          'returned_quantity', 0, 'batches', '[]'::jsonb
        ) ORDER BY i.line)
          FROM public.quote_item i JOIN public.product p ON p.id = i.product_id
         WHERE i.quote_id = v_quote.id AND i.deleted_at IS NULL
      ), '[]'::jsonb),
      'payments', '[]'::jsonb, 'returns', '[]'::jsonb
    );
  END IF;

  v_doc := app.sale_main_document(v_sale.id);
  RETURN pg_catalog.jsonb_build_object(
    'kind', 'sale', 'id', v_sale.id, 'code', v_sale.code, 'at', v_sale.sold_at, 'status', app.sale_search_status(v_sale),
    'type', CASE v_sale.fiscal_model WHEN '55' THEN 'nfe' ELSE 'nfce' END,
    'mine', v_sale.terminal_id = v_terminal.id, 'terminal', (SELECT t.name FROM public.terminal t WHERE t.id = v_sale.terminal_id),
    'subtotal', v_sale.subtotal, 'discount_total', v_sale.discount_total, 'total', v_sale.total,
    'customer_name', (SELECT c.name FROM public.customer c WHERE c.id = v_sale.customer_id),
    'seller_name', (SELECT u.name FROM public.user_account u WHERE u.id = v_sale.seller_id),
    'operator_name', (SELECT u.name FROM public.user_account u WHERE u.id = v_sale.sold_by),
    'canceled_at', v_sale.canceled_at, 'cancel_reason', v_sale.cancel_reason,
    'document', CASE WHEN v_doc.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'id', v_doc.id, 'model', v_doc.model, 'series', v_doc.series, 'number', v_doc.number, 'access_key', v_doc.access_key,
      'status', v_doc.status, 'protocol', v_doc.protocol, 'authorized_at', v_doc.authorized_at, 'simulated', v_doc.simulated,
      'environment', v_doc.environment
    ) END,
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', i.id, 'line', i.line, 'product_code', p.code, 'product_name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'discount', i.discount, 'total', i.total,
        'returned_quantity', COALESCE((SELECT pg_catalog.sum(ri.quantity) FROM public.sale_return_item ri
                                        WHERE ri.sale_item_id = i.id AND ri.deleted_at IS NULL), 0),
        'batches', CASE WHEN b.id IS NULL THEN '[]'::jsonb ELSE pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
          'batch_number', b.batch_number, 'expires_on', b.expires_on, 'ms_registration', b.ms_registration, 'quantity', i.quantity
        )) END
      ) ORDER BY i.line)
        FROM public.sale_item i
        JOIN public.product p ON p.id = i.product_id
        LEFT JOIN public.product_batch b ON b.id = i.batch_id
       WHERE i.sale_id = v_sale.id AND i.deleted_at IS NULL
    ), '[]'::jsonb),
    'payments', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', p.method, 'amount', p.amount, 'change', p.change_amount, 'card_brand', p.card_brand
      ) ORDER BY p.created_at, p.id)
        FROM public.sale_payment p WHERE p.sale_id = v_sale.id AND p.deleted_at IS NULL
    ), '[]'::jsonb),
    'returns', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('code', r.code, 'at', r.returned_at, 'total', r.total) ORDER BY r.returned_at)
        FROM public.sale_return r WHERE r.sale_id = v_sale.id AND r.deleted_at IS NULL
    ), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION app.require_sales_search_user(public.terminal, uuid), app.sale_search_status(public.sale),
  app.sale_main_document(uuid), app.pdv_sales_search(uuid, jsonb), app.pdv_sale_search_detail(uuid, text, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_sales_search(uuid, jsonb), app.pdv_sale_search_detail(uuid, text, uuid) TO farmaerp_app;
