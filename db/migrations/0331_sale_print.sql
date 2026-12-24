-- Up Migration

-- Registro da impressão dos comprovantes da venda (pedido de 24/12/2026, entrega 2). O caixa manda cada
-- passo como um registro novo: enviado, saiu da fila, parou, falhou, ficou em PDF ou "Já saiu". Nada é
-- alterado; a situação da venda é a do registro mais novo de cada comprovante. Venda sem registro
-- (antiga, importada ou com a impressão desligada) não é problema: só não tem o que mostrar.
CREATE TABLE sale_print (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Filial e terminal que imprimiram: na reimpressão, podem não ser os da venda.
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  sale_id uuid NOT NULL REFERENCES sale (id),
  -- Quem estava no caixa (vazio: o caixa já tinha fechado quando a fila respondeu).
  user_id uuid REFERENCES user_account (id),
  piece text NOT NULL CONSTRAINT sale_print_piece_check CHECK (piece IN ('receipt', 'cashback', 'check')),
  reprint boolean NOT NULL DEFAULT false,
  -- left: saiu da fila do Windows; confirmed: o operador disse que saiu; sent: impressora sem
  -- acompanhamento; pdf: a impressora do caixa é o PDF; pdf_fallback: era para sair no papel e ficou em PDF.
  outcome text NOT NULL CONSTRAINT sale_print_outcome_check
    CHECK (outcome IN ('left', 'confirmed', 'sent', 'pdf', 'pdf_fallback', 'stuck', 'removed', 'failed', 'unconfirmed')),
  reason text CONSTRAINT sale_print_reason_check
    CHECK (reason IN ('paper', 'door', 'jam', 'offline', 'paused', 'attention')),
  printer text NOT NULL CONSTRAINT sale_print_printer_check CHECK (pg_catalog.length(printer) BETWEEN 1 AND 200),
  printed_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX sale_print_sale_idx ON sale_print (sale_id, piece, printed_at DESC, id DESC);
CREATE INDEX sale_print_branch_idx ON sale_print (branch_id, printed_at DESC);
CREATE INDEX sale_print_terminal_id_idx ON sale_print (terminal_id);
CREATE INDEX sale_print_user_id_idx ON sale_print (user_id);
CALL app.apply_table_standard('public.sale_print');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_print
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'sale_id', 'user_id', 'piece', 'reprint', 'outcome', 'reason', 'printer', 'printed_at'
  );
CREATE POLICY sale_print_select ON sale_print FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
GRANT SELECT ON sale_print TO farmaerp_app;
CREATE VIEW v_sale_print WITH (security_invoker = true) AS
  SELECT * FROM sale_print WHERE deleted_at IS NULL;
GRANT SELECT ON v_sale_print TO farmaerp_app;

-- Situação que pede atenção: não há como dizer que o papel saiu.
CREATE FUNCTION app.print_outcome_problem(p_outcome text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(p_outcome IN ('pdf_fallback', 'stuck', 'removed', 'failed', 'unconfirmed'), false)
$$;

-- Situação da impressão da venda: o último registro de cada comprovante; com algum problema, ele vale.
CREATE FUNCTION app.sale_print_outcome(p_sale_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT last.outcome
    FROM (SELECT DISTINCT ON (p.piece) p.piece, p.outcome
            FROM public.sale_print p
           WHERE p.sale_id = p_sale_id AND p.deleted_at IS NULL
           ORDER BY p.piece, p.printed_at DESC, p.id DESC) last
   ORDER BY app.print_outcome_problem(last.outcome) DESC, last.piece = 'receipt' DESC, last.piece
   LIMIT 1
$$;

-- Histórico para a tela da venda.
CREATE FUNCTION app.sale_prints(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', p.id, 'at', p.printed_at, 'piece', p.piece, 'reprint', p.reprint, 'outcome', p.outcome,
             'problem', app.print_outcome_problem(p.outcome), 'reason', p.reason, 'printer', p.printer,
             'terminal', t.name, 'by', u.name) ORDER BY p.printed_at DESC, p.id DESC)
      FROM public.sale_print p
      JOIN public.terminal t ON t.id = p.terminal_id
      LEFT JOIN public.user_account u ON u.id = p.user_id
     WHERE p.sale_id = s.id AND p.deleted_at IS NULL), '[]'::jsonb)
    FROM public.sale s
   WHERE s.id = p_sale_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
     AND s.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', s.branch_id)
$$;

CREATE FUNCTION app.sync_apply_sale_print(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_sale uuid;
  v_user uuid;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR COALESCE(p_payload ->> 'sale_id', '') !~ uuid_any
     OR (p_payload ->> 'user_id') !~ uuid_any
     OR COALESCE(p_payload ->> 'piece', '') NOT IN ('receipt', 'cashback', 'check')
     OR COALESCE(p_payload ->> 'outcome', '') NOT IN ('left', 'confirmed', 'sent', 'pdf', 'pdf_fallback', 'stuck', 'removed', 'failed', 'unconfirmed')
     OR (p_payload ->> 'reason') NOT IN ('paper', 'door', 'jam', 'offline', 'paused', 'attention')
     OR pg_catalog.jsonb_typeof(p_payload -> 'reprint') IS DISTINCT FROM 'boolean'
     OR COALESCE(pg_catalog.length(p_payload ->> 'printer'), 0) NOT BETWEEN 1 AND 200
     OR COALESCE(p_payload ->> 'printed_at', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Registro de impressão fora do formato.';
  END IF;
  -- A venda pode ter ficado em conflito e não existir aqui: o registro da impressão não vira outro conflito.
  SELECT s.id INTO v_sale FROM public.sale s WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.economic_group_id = p_group_id;
  IF v_sale IS NULL THEN
    RETURN;
  END IF;
  SELECT u.id INTO v_user FROM public.user_account u WHERE u.id = (p_payload ->> 'user_id')::uuid AND u.economic_group_id = p_group_id;
  INSERT INTO public.sale_print (
    id, economic_group_id, branch_id, terminal_id, sale_id, user_id, piece, reprint, outcome, reason, printer, printed_at
  ) VALUES (
    (p_payload ->> 'id')::uuid, p_group_id, p_terminal.branch_id, p_terminal.id, v_sale, v_user, p_payload ->> 'piece',
    (p_payload ->> 'reprint')::boolean, p_payload ->> 'outcome', p_payload ->> 'reason', p_payload ->> 'printer',
    (p_payload ->> 'printed_at')::timestamptz
  ) ON CONFLICT (id) DO NOTHING;
END;
$$;

-- O caixa sobe cada passo da impressão como um item próprio.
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
      PERFORM app.sync_apply_sale_discount_mode(p_payload);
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
    WHEN 'credit_receipt' THEN
      PERFORM app.sync_apply_credit_receipt(p_terminal, p_group_id, p_payload);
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
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    WHEN 'sale_checkout' THEN
      PERFORM app.sync_apply_sale_checkout(p_terminal, p_group_id, p_payload);
    WHEN 'sale_invoice_document' THEN
      PERFORM app.sync_apply_sale_invoice_document(p_terminal, p_group_id, p_payload);
    WHEN 'table_layout' THEN
      PERFORM app.sync_apply_table_layout(p_terminal, p_group_id, p_payload);
    WHEN 'purchase_request' THEN
      PERFORM app.sync_apply_purchase_request(p_terminal, p_group_id, p_payload);
    WHEN 'sale_print' THEN
      PERFORM app.sync_apply_sale_print(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- A lista de vendas ganha a situação do comprovante e o filtro "não confirmado".
DROP FUNCTION app.list_sales(uuid, date, date, text, text);
CREATE FUNCTION app.list_sales(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_situation text DEFAULT NULL::text,
  p_fiscal text DEFAULT NULL::text, p_print text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code text, branch_id uuid, branch_name text, terminal_name text, sold_at timestamp with time zone, operator_name text, customer_name text, total numeric, item_count integer, payment_methods text[], fiscal_status text, alert_count integer, situation text, can_resend boolean, resend_requested boolean, print_outcome text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT page.*,
         -- Pode ser pedida ao caixa: a mesma conferência de app.request_nfce_resend, só para as linhas da página.
         page.fiscal_status NOT IN ('authorized', 'canceled')
           AND page.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.pdv_resend'))::uuid[])
           AND EXISTS (SELECT 1 FROM public.sale x WHERE x.id = page.id AND app.nfce_resend_allowed(x))
           AND NOT EXISTS (SELECT 1 FROM public.nfce_resend_request r WHERE r.sale_id = page.id AND r.status = 'pending' AND r.deleted_at IS NULL),
         EXISTS (SELECT 1 FROM public.nfce_resend_request r WHERE r.sale_id = page.id AND r.status = 'pending' AND r.deleted_at IS NULL),
         app.sale_print_outcome(page.id)
    FROM (
  SELECT * FROM (
    SELECT s.id, s.code, s.branch_id, b.name, t.name, s.sold_at, u.name, c.name, s.total,
           (SELECT pg_catalog.count(*)::integer FROM public.sale_item i WHERE i.sale_id = s.id AND i.deleted_at IS NULL),
           ARRAY(SELECT DISTINCT p.method FROM public.sale_payment p WHERE p.sale_id = s.id AND p.deleted_at IS NULL ORDER BY 1),
           s.fiscal_status,
           (SELECT pg_catalog.count(*)::integer FROM public.sale_alert a WHERE a.sale_id = s.id AND a.deleted_at IS NULL),
           app.sale_situation(s) AS situation
      FROM public.sale s
      JOIN public.branch b ON b.id = s.branch_id
      JOIN public.terminal t ON t.id = s.terminal_id
      JOIN public.user_account u ON u.id = s.sold_by
      LEFT JOIN public.customer c ON c.id = s.customer_id
     WHERE (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
       AND s.economic_group_id = (SELECT app.current_user_group())
       AND s.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
       AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
       AND (p_from IS NULL OR s.sold_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
       AND (p_to IS NULL OR s.sold_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
       -- unauthorized: tudo o que ainda não foi autorizado, em venda não cancelada (o que dá para reenviar).
       AND (p_fiscal IS NULL OR s.fiscal_status = p_fiscal
            OR (p_fiscal = 'unauthorized' AND s.fiscal_status IN ('pending', 'rejected', 'contingency') AND s.canceled_at IS NULL))
       -- unconfirmed: algum comprovante da venda parou na fila, falhou ou ficou sem confirmação.
       AND (p_print IS NULL OR (p_print = 'unconfirmed' AND app.print_outcome_problem(app.sale_print_outcome(s.id))))
  ) AS listed
   WHERE p_situation IS NULL OR listed.situation = p_situation
   ORDER BY listed.sold_at DESC, listed.id DESC
   LIMIT 500
  ) AS page
   ORDER BY page.sold_at DESC, page.id DESC
$function$;

-- A consulta de vendas do caixa também.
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
           'series', d.series, 'number', d.number, 'document_status', d.status, 'simulated', COALESCE(d.simulated, false),
           'print_outcome', CASE WHEN f.kind = 'sale' THEN app.sale_print_outcome(f.id) END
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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_prints(uuid), app.list_sales(uuid, date, date, text, text, text) TO farmaerp_app;
