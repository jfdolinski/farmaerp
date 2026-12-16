-- Up Migration

-- Consulta de vendas no PDV: reimpressão de qualquer venda e cupom de conferência.
--   * A consulta pode olhar todas as lojas do grupo (opção "Todas as lojas"): entram as filiais em
--     que quem está no caixa tem a permissão de consultar vendas no PDV. Sem a opção, só a filial do
--     caixa, como antes. O detalhe aceita venda de qualquer uma dessas filiais.
--   * Reimprimir: a 2ª via sai da nota guardada na central (o XML autorizado), para venda de qualquer
--     caixa. Só nota autorizada (ou emitida em contingência); cancelada não reimprime (FA345).
--   * Cupom de conferência: os dados para o caixa imprimir um cupom com códigos de barras do vendedor,
--     do CPF/CNPJ na nota e de cada produto (com a quantidade), para repor a venda numa venda nova.
--     O código de cada item é decidido aqui: o do lote (só se o lote é da filial do caixa e tem saldo,
--     porque o caixa só conhece esses lotes), senão o código de barras do produto lido no caixa
--     (sem fracionamento, para a quantidade valer em unidades), senão o código interno do produto.
--     Venda cancelada não tem cupom (FA346).

-- Filiais que a consulta alcança: a do caixa ou, com p_all, todas as filiais do grupo em que a pessoa
-- tem a permissão (a do caixa já foi conferida por app.require_sales_search_user).
CREATE FUNCTION app.pdv_sales_search_branches(p_terminal public.terminal, p_user_id uuid, p_all boolean) RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN NOT COALESCE(p_all, false) THEN ARRAY[p_terminal.branch_id] ELSE ARRAY(
    SELECT b.id
      FROM public.branch here
      JOIN public.company hc ON hc.id = here.company_id
      JOIN public.company c ON c.economic_group_id = hc.economic_group_id
      JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
     WHERE here.id = p_terminal.branch_id
       AND (b.id = p_terminal.branch_id OR app.user_has_permission(p_user_id, 'pdv.sales_search', b.id))
     ORDER BY b.id
  ) END
$$;

-- Lista da consulta. Filtro: {from, to, types, statuses, limit, all_branches}; all_branches (opcional)
-- abre a consulta para as filiais do grupo em que a pessoa tem a permissão. Cada linha diz a loja.
CREATE OR REPLACE FUNCTION app.pdv_sales_search(p_user_id uuid, p_filter jsonb) RETURNS jsonb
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
  v_all boolean;
  v_branches uuid[];
BEGIN
  PERFORM app.require_sales_search_user(v_terminal, p_user_id);
  BEGIN
    v_from := (p_filter ->> 'from')::timestamptz;
    v_to := (p_filter ->> 'to')::timestamptz;
    v_types := ARRAY(SELECT pg_catalog.jsonb_array_elements_text(COALESCE(p_filter -> 'types', '[]'::jsonb)));
    v_statuses := ARRAY(SELECT pg_catalog.jsonb_array_elements_text(COALESCE(p_filter -> 'statuses', '[]'::jsonb)));
    v_limit := COALESCE((p_filter ->> 'limit')::integer, 300);
    v_all := COALESCE((p_filter ->> 'all_branches')::boolean, false);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'O período da consulta de vendas não é válido.' USING ERRCODE = 'FA709', DETAIL = 'Filtro ilegível.';
  END;
  IF v_from IS NULL OR v_to IS NULL OR v_to <= v_from OR v_to - v_from > interval '31 days' OR v_limit NOT BETWEEN 1 AND 300
     OR NOT v_types <@ ARRAY['nfce', 'nfe', 'quote'] OR NOT v_statuses <@ ARRAY['authorized', 'canceled', 'returned'] THEN
    RAISE EXCEPTION 'O período da consulta de vendas não é válido.'
      USING ERRCODE = 'FA709', DETAIL = pg_catalog.format('%s a %s; tipos %s; situações %s.', v_from, v_to, v_types, v_statuses);
  END IF;
  v_branches := app.pdv_sales_search_branches(v_terminal, p_user_id, v_all);

  WITH sales AS (
    SELECT s.*, app.sale_search_status(s) AS search_status,
           CASE s.fiscal_model WHEN '55' THEN 'nfe' ELSE 'nfce' END AS search_type
      FROM public.sale s
     WHERE s.branch_id = ANY (v_branches) AND s.sold_at >= v_from AND s.sold_at < v_to
       AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
  ), found AS (
    SELECT 'sale' AS kind, s.id, s.search_type AS type, s.code, s.sold_at AS at, s.branch_id, s.terminal_id, s.customer_id, s.seller_id,
           s.sold_by AS operator_id, s.total, s.search_status AS status
      FROM sales s
     WHERE (pg_catalog.cardinality(v_types) = 0 OR s.search_type = ANY (v_types))
       AND (pg_catalog.cardinality(v_statuses) = 0 OR s.search_status = ANY (v_statuses))
    UNION ALL
    SELECT 'quote', q.id, 'quote', q.code, q.quoted_at, q.branch_id, q.terminal_id, q.customer_id, q.seller_id, NULL::uuid, q.total, q.status
      FROM public.quote q
     WHERE q.branch_id = ANY (v_branches) AND q.quoted_at >= v_from AND q.quoted_at < v_to AND q.deleted_at IS NULL
       AND (pg_catalog.cardinality(v_types) = 0 OR 'quote' = ANY (v_types))
  ), page AS (
    SELECT * FROM found ORDER BY at DESC, id DESC LIMIT v_limit + 1
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'kind', f.kind, 'id', f.id, 'type', f.type, 'code', f.code, 'at', f.at, 'status', f.status, 'total', f.total,
           'mine', f.terminal_id = v_terminal.id, 'terminal', t.name,
           'branch', b.name, 'here', f.branch_id = v_terminal.branch_id,
           'customer_name', c.name, 'seller_name', seller.name, 'operator_name', operator.name,
           'payments', (SELECT pg_catalog.jsonb_agg(DISTINCT p.method) FROM public.sale_payment p
                         WHERE f.kind = 'sale' AND p.sale_id = f.id AND p.deleted_at IS NULL),
           'series', d.series, 'number', d.number, 'document_status', d.status, 'simulated', COALESCE(d.simulated, false)
         ) ORDER BY f.at DESC, f.id DESC), '[]'::jsonb)
    INTO v_rows
    FROM page f
    JOIN public.branch b ON b.id = f.branch_id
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

-- Detalhe da venda ou do orçamento de uma das filiais que a consulta alcança (com a loja).
CREATE OR REPLACE FUNCTION app.pdv_sale_search_detail(p_user_id uuid, p_kind text, p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_sale public.sale;
  v_quote public.quote;
  v_doc public.fiscal_document;
  v_branches uuid[];
BEGIN
  PERFORM app.require_sales_search_user(v_terminal, p_user_id);
  v_branches := app.pdv_sales_search_branches(v_terminal, p_user_id, true);
  IF p_kind = 'sale' THEN
    SELECT * INTO v_sale FROM public.sale s
     WHERE s.id = p_id AND s.branch_id = ANY (v_branches) AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL);
  ELSIF p_kind = 'quote' THEN
    SELECT * INTO v_quote FROM public.quote q WHERE q.id = p_id AND q.branch_id = ANY (v_branches) AND q.deleted_at IS NULL;
  END IF;
  IF v_sale.id IS NULL AND v_quote.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s %s.', p_kind, p_id);
  END IF;

  IF v_quote.id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object(
      'kind', 'quote', 'id', v_quote.id, 'code', v_quote.code, 'at', v_quote.quoted_at, 'status', v_quote.status,
      'expires_at', v_quote.expires_at, 'mine', v_quote.terminal_id = v_terminal.id,
      'branch', (SELECT b.name FROM public.branch b WHERE b.id = v_quote.branch_id), 'here', v_quote.branch_id = v_terminal.branch_id,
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
    'branch', (SELECT b.name FROM public.branch b WHERE b.id = v_sale.branch_id), 'here', v_sale.branch_id = v_terminal.branch_id,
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

-- Venda que a consulta alcança (de qualquer filial permitida), para imprimir. FA006: não achou.
CREATE FUNCTION app.pdv_print_sale(p_terminal public.terminal, p_user_id uuid, p_sale_id uuid) RETURNS public.sale
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.sale;
BEGIN
  PERFORM app.require_sales_search_user(p_terminal, p_user_id);
  SELECT * INTO v_sale FROM public.sale s
   WHERE s.id = p_sale_id AND s.branch_id = ANY (app.pdv_sales_search_branches(p_terminal, p_user_id, true))
     AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL);
  IF v_sale.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Venda %s.', p_sale_id);
  END IF;
  RETURN v_sale;
END;
$$;

-- Nota da venda para a 2ª via no caixa: os dados e o XML guardados na central. Só autorizada ou em
-- contingência (as que valem como DANFE); cancelada, pendente ou recusada: FA345.
CREATE FUNCTION app.pdv_sale_reprint(p_user_id uuid, p_sale_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_sale public.sale := app.pdv_print_sale(v_terminal, p_user_id, p_sale_id);
  v_doc public.fiscal_document := app.sale_main_document(v_sale.id);
BEGIN
  IF v_doc.id IS NULL OR v_doc.status NOT IN ('authorized', 'contingency') OR v_sale.fiscal_status = 'canceled' THEN
    RAISE EXCEPTION 'Esta venda não tem nota autorizada para reimprimir.'
      USING ERRCODE = 'FA345', DETAIL = pg_catalog.format('Venda %s, nota %s.', v_sale.id, COALESCE(v_doc.status, 'ausente'));
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'sale_id', v_sale.id, 'sale_code', v_sale.code,
    'id', v_doc.id, 'model', v_doc.model, 'series', v_doc.series, 'number', v_doc.number, 'access_key', v_doc.access_key,
    'environment', v_doc.environment, 'emission_type', v_doc.emission_type, 'status', v_doc.status, 'protocol', v_doc.protocol,
    'status_code', v_doc.status_code, 'reason', v_doc.reason, 'xml', v_doc.xml, 'emitted_at', v_doc.emitted_at,
    'authorized_at', v_doc.authorized_at, 'simulated', v_doc.simulated
  );
END;
$$;

-- Cupom de conferência: loja, venda, nota, vendedor (código e nome), CPF/CNPJ na nota e os itens com o
-- código que o caixa lê (scan_code). Venda cancelada: FA346.
CREATE FUNCTION app.pdv_sale_check_coupon(p_user_id uuid, p_sale_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  v_sale public.sale := app.pdv_print_sale(v_terminal, p_user_id, p_sale_id);
  v_doc public.fiscal_document := app.sale_main_document(v_sale.id);
BEGIN
  IF v_sale.fiscal_status = 'canceled' OR v_sale.canceled_at IS NOT NULL OR v_doc.status = 'canceled' THEN
    RAISE EXCEPTION 'Esta venda foi cancelada e não tem cupom de conferência.'
      USING ERRCODE = 'FA346', DETAIL = pg_catalog.format('Venda %s cancelada.', v_sale.id);
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'sale_id', v_sale.id, 'sale_code', v_sale.code, 'sold_at', v_sale.sold_at,
    'company', (SELECT pg_catalog.jsonb_build_object('trade_name', c.trade_name, 'legal_name', c.legal_name)
                  FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = v_sale.branch_id),
    'branch', (SELECT pg_catalog.jsonb_build_object('name', b.name) FROM public.branch b WHERE b.id = v_sale.branch_id),
    'terminal', (SELECT pg_catalog.jsonb_build_object('name', t.name, 'number', t.number) FROM public.terminal t WHERE t.id = v_sale.terminal_id),
    'document', CASE WHEN v_doc.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'model', v_doc.model, 'series', v_doc.series, 'number', v_doc.number, 'status', v_doc.status
    ) END,
    'seller', (SELECT pg_catalog.jsonb_build_object('code', u.code, 'name', u.name) FROM public.user_account u WHERE u.id = v_sale.seller_id),
    'invoice_document', v_sale.invoice_document,
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name, 'quantity', i.quantity,
        'batch_number', b.batch_number,
        'scan_code', COALESCE(
          -- O caixa só conhece os lotes da filial dele com saldo (app.pdv_stock_data).
          CASE WHEN b.branch_id = v_terminal.branch_id AND EXISTS (
            SELECT 1 FROM public.stock_balance sb
             WHERE sb.batch_id = b.id AND sb.branch_id = v_terminal.branch_id AND sb.deleted_at IS NULL AND sb.quantity <> 0
          ) THEN b.barcode END,
          bc.code, p.code::text)
      ) ORDER BY i.line)
        FROM public.sale_item i
        JOIN public.product p ON p.id = i.product_id
        LEFT JOIN public.product_batch b ON b.id = i.batch_id
        LEFT JOIN LATERAL (
          SELECT pb.code FROM public.product_barcode pb
           WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.scan_enabled AND pb.code ~ '^[0-9]+$'
             AND (pb.fraction_quantity IS NULL OR pb.fraction_quantity = 1)
           ORDER BY pb.is_primary DESC, pb.code
           LIMIT 1
        ) bc ON true
       WHERE i.sale_id = v_sale.id AND i.deleted_at IS NULL
    ), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION app.pdv_sales_search_branches(public.terminal, uuid, boolean), app.pdv_print_sale(public.terminal, uuid, uuid),
  app.pdv_sale_reprint(uuid, uuid), app.pdv_sale_check_coupon(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_sale_reprint(uuid, uuid), app.pdv_sale_check_coupon(uuid, uuid) TO farmaerp_app;
