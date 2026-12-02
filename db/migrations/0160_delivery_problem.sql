-- Up Migration

-- Problema da entrega contado pelo Flow (delivery.problem) e a correção do endereço no FarmaERP.
--   * O Flow avisa quando a entrega parou antes de virar chamada: endereço que o mapa não achou
--     (corrige aqui), origem da loja ou chamada que falhou (corrige a loja, no Flow).
--     "problem": null apaga o aviso.
--   * Corrigir endereço: o caixa manda o endereço novo ao Flow (POST /erp/v1/deliveries/{id}/address).
--     A entrega fica com o endereço novo, e a troca fica num histórico que não muda.

ALTER TABLE sale_delivery
  ADD COLUMN problem_code text CONSTRAINT sale_delivery_problem_code_check CHECK (problem_code ~ '^[A-Z][A-Z0-9_]{0,39}$'),
  ADD COLUMN problem_fixed_in text CONSTRAINT sale_delivery_problem_fixed_in_check CHECK (problem_fixed_in IN ('farmaerp', 'flow')),
  ADD COLUMN problem_message text CONSTRAINT sale_delivery_problem_message_check
    CHECK (pg_catalog.length(pg_catalog.btrim(problem_message)) BETWEEN 1 AND 500),
  ADD COLUMN problem_fix text CONSTRAINT sale_delivery_problem_fix_check CHECK (pg_catalog.length(pg_catalog.btrim(problem_fix)) BETWEEN 1 AND 1000),
  ADD COLUMN problem_detail text CONSTRAINT sale_delivery_problem_detail_check
    CHECK (pg_catalog.length(pg_catalog.btrim(problem_detail)) BETWEEN 1 AND 300),
  -- Hora do último aviso de problema (também o que apagou): aviso mais antigo não muda nada.
  ADD COLUMN problem_at timestamptz,
  ADD CONSTRAINT sale_delivery_problem_check CHECK (
    (problem_code IS NULL) = (problem_fixed_in IS NULL) AND (problem_code IS NULL) = (problem_message IS NULL)
    AND (problem_code IS NOT NULL OR (problem_fix IS NULL AND problem_detail IS NULL))
  );
-- O endereço e a referência mudam só pela correção (com histórico).
DROP TRIGGER block_immutable_columns ON sale_delivery;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_delivery
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_id', 'contact_name', 'phone', 'note', 'mode', 'scheduled_for', 'fee',
    'fee_source', 'payment_on_delivery', 'change_for');
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

CREATE TABLE sale_delivery_address_change (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  sale_delivery_id uuid NOT NULL REFERENCES sale_delivery (id),
  old_address text NOT NULL,
  new_address text NOT NULL CONSTRAINT sale_delivery_address_change_new_check
    CHECK (pg_catalog.length(pg_catalog.btrim(new_address)) BETWEEN 5 AND 300),
  old_reference text,
  new_reference text CONSTRAINT sale_delivery_address_change_reference_check
    CHECK (pg_catalog.length(pg_catalog.btrim(new_reference)) BETWEEN 1 AND 200),
  -- sent: o Flow aceitou e procura de novo; already_assigned: a loja já tinha chamado o entregador.
  outcome text NOT NULL CONSTRAINT sale_delivery_address_change_outcome_check CHECK (outcome IN ('sent', 'already_assigned')),
  user_id uuid NOT NULL REFERENCES user_account (id),
  terminal_id uuid REFERENCES terminal (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX sale_delivery_address_change_delivery_idx ON sale_delivery_address_change (sale_delivery_id, created_at);
CREATE INDEX sale_delivery_address_change_economic_group_id_idx ON sale_delivery_address_change (economic_group_id);
CREATE INDEX sale_delivery_address_change_user_idx ON sale_delivery_address_change (user_id);
CREATE INDEX sale_delivery_address_change_terminal_idx ON sale_delivery_address_change (terminal_id);
CALL app.apply_table_standard('public.sale_delivery_address_change');
CREATE TRIGGER block_history_update BEFORE UPDATE ON sale_delivery_address_change
  FOR EACH ROW EXECUTE FUNCTION app.block_history_update();
CREATE POLICY sale_delivery_address_change_select ON sale_delivery_address_change FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_sale_delivery_address_change WITH (security_invoker = true) AS
  SELECT * FROM sale_delivery_address_change WHERE deleted_at IS NULL;
GRANT SELECT ON sale_delivery_address_change, v_sale_delivery_address_change TO farmaerp_app;

-- Aviso delivery.problem (rotina do Flow): grava ou apaga o problema da entrega da filial. Aviso mais
-- antigo que o último não muda nada. Devolve se a entrega foi achada.
CREATE FUNCTION app.flow_delivery_problem(p_branch_id uuid, p_delivery_id uuid, p_flow_id text, p_at timestamptz, p_problem jsonb)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d public.sale_delivery;
  v_code text := p_problem ->> 'code';
  v_fixed text := p_problem ->> 'fixed_in';
  v_message text := app.clean_text(p_problem ->> 'message');
  v_fix text := app.clean_text(p_problem ->> 'fix');
  v_detail text := app.clean_text(p_problem ->> 'detail');
BEGIN
  PERFORM app.require_flow_worker();
  IF p_at IS NULL OR p_at > pg_catalog.now() + interval '1 day'
     OR COALESCE(pg_catalog.jsonb_typeof(p_problem), 'null') NOT IN ('object', 'null')
     OR (pg_catalog.jsonb_typeof(p_problem) = 'object' AND (
           COALESCE(v_code !~ '^[A-Z][A-Z0-9_]{0,39}$', true)
           OR v_message IS NULL OR pg_catalog.length(v_message) > 500
           OR pg_catalog.length(v_fix) > 1000 OR pg_catalog.length(v_detail) > 300
           OR COALESCE(v_fixed, '') NOT IN ('farmaerp', 'flow', ''))) THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Problema da entrega fora do formato.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = p_branch_id AND x.external_id IS NOT DISTINCT FROM p_flow_id AND x.deleted_at IS NULL
   FOR UPDATE;
  IF d.id IS NULL THEN
    RETURN false;
  END IF;
  IF d.problem_at IS NOT NULL AND p_at < d.problem_at THEN
    RETURN true;
  END IF;
  -- Código desconhecido sem fixed_in: a correção é da loja, no Flow.
  UPDATE public.sale_delivery x
     SET problem_code = v_code,
         problem_fixed_in = CASE WHEN v_code IS NULL THEN NULL
                                 WHEN v_fixed IN ('farmaerp', 'flow') THEN v_fixed
                                 WHEN v_code = 'ADDRESS_NOT_FOUND' THEN 'farmaerp' ELSE 'flow' END,
         problem_message = v_message, problem_fix = v_fix, problem_detail = v_detail, problem_at = p_at
   WHERE x.id = d.id;
  RETURN true;
END;
$$;

-- Corrigir endereço, antes de chamar o Flow: a entrega da filial do terminal, enviada ao Flow e com o
-- problema de endereço (corrige aqui), com a chave da filial e o CNPJ que o Flow confere.
CREATE FUNCTION app.pdv_delivery_address_target(p_user_id uuid, p_delivery_id uuid) RETURNS TABLE (
  out_branch_id uuid, out_flow_id text, out_cnpj text, out_key bytea
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  d public.sale_delivery;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u JOIN public.branch b ON b.id = terminal_row.branch_id
                   JOIN public.company c ON c.id = b.company_id
                  WHERE u.id = p_user_id AND u.economic_group_id = c.economic_group_id AND u.is_active AND u.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Correção de endereço sem usuário do grupo.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = terminal_row.branch_id AND x.deleted_at IS NULL;
  IF d.id IS NULL OR d.external_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Entrega sem número do Flow nesta filial.';
  END IF;
  IF d.problem_fixed_in IS DISTINCT FROM 'farmaerp' THEN
    RAISE EXCEPTION 'Esta entrega não tem endereço para corrigir.' USING ERRCODE = 'FA011', DETAIL = 'Entrega sem problema a corrigir no FarmaERP.';
  END IF;
  RETURN QUERY
    SELECT d.branch_id, d.external_id, b.cnpj::text, k.encrypted_key
      FROM public.branch b
      LEFT JOIN public.branch_flow_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
     WHERE b.id = d.branch_id;
END;
$$;

-- Corrigir endereço, depois do Flow: aceito (sent) ou a loja já tinha chamado o entregador
-- (already_assigned). A entrega fica com o endereço novo e o aviso sai; fica no histórico.
CREATE FUNCTION app.pdv_delivery_address_corrected(
  p_user_id uuid, p_delivery_id uuid, p_address text, p_reference text, p_outcome text
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  d public.sale_delivery;
  v_address text := app.clean_text(p_address);
  v_reference text := app.clean_text(p_reference);
BEGIN
  IF p_outcome IS NULL OR p_outcome NOT IN ('sent', 'already_assigned')
     OR v_address IS NULL OR pg_catalog.length(v_address) NOT BETWEEN 5 AND 300 OR pg_catalog.length(v_reference) > 200 THEN
    RAISE EXCEPTION 'O endereço da entrega não é válido.' USING ERRCODE = 'FA012', DETAIL = 'Correção fora do formato.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = terminal_row.branch_id AND x.deleted_at IS NULL
   FOR UPDATE;
  IF d.id IS NULL OR d.external_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Entrega sem número do Flow nesta filial.';
  END IF;
  INSERT INTO public.sale_delivery_address_change (
    economic_group_id, sale_delivery_id, old_address, new_address, old_reference, new_reference, outcome, user_id, terminal_id
  ) VALUES (d.economic_group_id, d.id, d.address, v_address, d.reference, v_reference, p_outcome, p_user_id, terminal_row.id);
  UPDATE public.sale_delivery x
     SET address = v_address, reference = v_reference,
         problem_code = NULL, problem_fixed_in = NULL, problem_message = NULL, problem_fix = NULL, problem_detail = NULL
   WHERE x.id = d.id;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_deliveries() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  today_start timestamptz := ((pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date)::timestamp AT TIME ZONE 'America/Sao_Paulo';
BEGIN
  RETURN pg_catalog.jsonb_build_object(
    'deliveries', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', d.id, 'sale_id', s.id, 'sale_code', s.code, 'sold_at', s.sold_at, 'total', s.total,
               'customer_name', c.name, 'address', d.address, 'reference', d.reference, 'contact_name', d.contact_name,
               'phone', d.phone, 'note', d.note, 'mode', d.mode, 'scheduled_for', d.scheduled_for, 'fee', d.fee,
               'status', d.status, 'external_id', d.external_id, 'flow_status', d.flow_status, 'flow_status_at', d.flow_status_at,
               'route_code', d.route_code, 'driver_name', d.driver_name, 'customer_id', s.customer_id,
               'problem', CASE WHEN d.problem_code IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'code', d.problem_code, 'fixed_in', d.problem_fixed_in, 'message', d.problem_message,
                 'fix', d.problem_fix, 'detail', d.problem_detail, 'at', d.problem_at) END,
               'payment_on_delivery', d.payment_on_delivery, 'change_for', d.change_for,
               'change_out', app.delivery_change_out(d.id), 'due', app.delivery_due(d.id),
               'planned', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', p.method, 'amount', p.amount) ORDER BY p.method)
                   FROM public.sale_payment p WHERE p.sale_id = s.id AND p.on_delivery AND p.deleted_at IS NULL), '[]'::jsonb),
               'sale_session_id', s.cash_session_id,
               'sale_session_open', ss.status = 'open',
               'settle_session_id', d.settle_session_id, 'claimed_at', d.claimed_at,
               'settle_terminal', st.name, 'settled_at', d.settled_at,
               'receipts', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', r.method, 'amount', r.amount) ORDER BY r.method)
                   FROM public.delivery_receipt r WHERE r.sale_delivery_id = d.id AND r.deleted_at IS NULL), '[]'::jsonb),
               'canceled', s.canceled_at IS NOT NULL
             ) ORDER BY s.sold_at DESC, d.id)
        FROM public.sale_delivery d
        JOIN public.sale s ON s.id = d.sale_id
        JOIN public.cash_session ss ON ss.id = s.cash_session_id
        LEFT JOIN public.customer c ON c.id = s.customer_id
        LEFT JOIN public.cash_session sst ON sst.id = d.settle_session_id
        LEFT JOIN public.terminal st ON st.id = sst.terminal_id
       WHERE d.branch_id = terminal_row.branch_id AND d.deleted_at IS NULL
         AND ((d.payment_on_delivery AND d.settled_at IS NULL AND s.canceled_at IS NULL) OR s.sold_at >= today_start)
    ), '[]'::jsonb),
    'flow_orders', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'sale_id', s.id, 'sale_code', s.code, 'sold_at', s.sold_at, 'total', s.total, 'order', q.external_id,
               'quote_code', q.code, 'customer_name', COALESCE(c.name, q.contact_name), 'address', q.delivery_address,
               'prepaid', q.prepaid) ORDER BY s.sold_at DESC, s.id)
        FROM public.sale s
        JOIN public.quote q ON q.id = s.quote_id AND q.source = 'flow' AND q.fulfillment = 'delivery'
        LEFT JOIN public.customer c ON c.id = s.customer_id
       WHERE s.branch_id = terminal_row.branch_id AND s.deleted_at IS NULL AND s.sold_at >= today_start
         AND NOT EXISTS (SELECT 1 FROM public.sale_delivery d WHERE d.sale_id = s.id AND d.deleted_at IS NULL)
    ), '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.sale_delivery_detail(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'address', d.address, 'contact_name', d.contact_name, 'phone', d.phone, 'note', d.note, 'status', d.status,
    'external_id', d.external_id, 'attempts', d.attempts, 'last_error', d.last_error, 'sent_at', d.sent_at,
    'created_at', d.created_at, 'flow_status', d.flow_status, 'flow_status_at', d.flow_status_at,
    'mode', d.mode, 'scheduled_for', d.scheduled_for, 'fee', d.fee, 'payment_on_delivery', d.payment_on_delivery,
    'change_for', d.change_for, 'due', app.delivery_due(d.id), 'settled_at', d.settled_at,
    'route_code', d.route_code, 'driver_name', d.driver_name, 'accepted_sent_at', d.accepted_sent_at,
    'finished_sent_at', d.finished_sent_at, 'notice_error', d.notice_error, 'reference', d.reference,
    'problem', CASE WHEN d.problem_code IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'code', d.problem_code, 'fixed_in', d.problem_fixed_in, 'message', d.problem_message,
                 'fix', d.problem_fix, 'detail', d.problem_detail, 'at', d.problem_at) END,
    'address_changes', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'old_address', h.old_address, 'new_address', h.new_address, 'outcome', h.outcome, 'by', u.name, 'at', h.created_at)
                         ORDER BY h.created_at)
                           FROM public.sale_delivery_address_change h LEFT JOIN public.user_account u ON u.id = h.user_id
                          WHERE h.sale_delivery_id = d.id AND h.deleted_at IS NULL), '[]'::jsonb),
    'receipts', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', r.method, 'amount', r.amount) ORDER BY r.method)
                            FROM public.delivery_receipt r WHERE r.sale_delivery_id = d.id AND r.deleted_at IS NULL), '[]'::jsonb))
    FROM public.sale_delivery d
    JOIN public.sale s ON s.id = d.sale_id
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL AND s.deleted_at IS NULL
     AND d.economic_group_id = app.current_user_group() AND app.has_permission('sales.view', d.branch_id)
$$;

REVOKE ALL ON FUNCTION app.flow_delivery_problem(uuid, uuid, text, timestamptz, jsonb), app.pdv_delivery_address_target(uuid, uuid),
  app.pdv_delivery_address_corrected(uuid, uuid, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_delivery_problem(uuid, uuid, text, timestamptz, jsonb), app.pdv_delivery_address_target(uuid, uuid),
  app.pdv_delivery_address_corrected(uuid, uuid, text, text, text) TO farmaerp_app;
