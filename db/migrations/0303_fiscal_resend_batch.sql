-- Up Migration

-- Reenvio das notas (pedido de 21/12/2026):
-- * a lista de vendas filtra pela situação da nota fiscal, no banco (a lista para em 500 vendas);
-- * vários pedidos de reenvio ao caixa de uma vez, cada venda com o seu resultado;
-- * o reenvio pela central ganha uma trava por nota (o botão, a rotina e outra pessoa não mandam a
--   mesma nota ao mesmo tempo) e o registro de quem pediu cada tentativa;
-- * a plataforma, dentro de um cliente para alterar, passa a poder reenviar, e só isso.

-- ===== Tentativas de reenvio pela central =====

CREATE TABLE fiscal_resend_attempt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  fiscal_document_id uuid NOT NULL REFERENCES fiscal_document (id),
  -- Vazio: a rotina automática.
  requested_by uuid REFERENCES user_account (id),
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  result text CONSTRAINT fiscal_resend_attempt_result_check CHECK (result IN ('authorized', 'refused', 'unavailable', 'failed', 'expired')),
  message text CONSTRAINT fiscal_resend_attempt_message_check CHECK (length(message) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT fiscal_resend_attempt_finished_check CHECK ((finished_at IS NULL) = (result IS NULL))
);
-- Um reenvio por nota de cada vez.
CREATE UNIQUE INDEX fiscal_resend_attempt_open_key ON fiscal_resend_attempt (fiscal_document_id) WHERE finished_at IS NULL AND deleted_at IS NULL;
CREATE INDEX fiscal_resend_attempt_document_idx ON fiscal_resend_attempt (fiscal_document_id, started_at DESC);
CREATE INDEX fiscal_resend_attempt_economic_group_id_idx ON fiscal_resend_attempt (economic_group_id);
CREATE INDEX fiscal_resend_attempt_branch_id_idx ON fiscal_resend_attempt (branch_id);
CREATE INDEX fiscal_resend_attempt_requested_by_idx ON fiscal_resend_attempt (requested_by);
CALL app.apply_table_standard('public.fiscal_resend_attempt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_resend_attempt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'fiscal_document_id', 'requested_by', 'started_at');
-- A tela lê pela auditoria da venda (com a permissão de ver as vendas da filial).
CREATE POLICY fiscal_resend_attempt_select ON fiscal_resend_attempt FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_fiscal_resend_attempt WITH (security_invoker = true) AS SELECT * FROM fiscal_resend_attempt WHERE deleted_at IS NULL;
GRANT SELECT ON fiscal_resend_attempt, v_fiscal_resend_attempt TO farmaerp_app;

-- ===== Plataforma: só o reenvio =====

-- Quem está como usuário da plataforma precisa estar mesmo dentro deste cliente para alterar: ainda
-- administra a plataforma, a entrada está aberta, nas 2 horas, e a sessão não foi encerrada.
CREATE FUNCTION app.platform_entry_open() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.platform_access a
      JOIN public.user_account u ON u.id = a.acting_user_id AND u.platform_user_id = a.user_id
                                AND u.economic_group_id = a.economic_group_id AND u.is_active AND u.deleted_at IS NULL
      JOIN public.platform_admin p ON p.user_id = a.user_id AND p.deleted_at IS NULL
      JOIN public.user_session s ON s.id = a.session_id AND s.revoked_at IS NULL AND s.deleted_at IS NULL
     WHERE a.acting_user_id = app.current_user_id() AND a.can_change AND a.ended_at IS NULL AND a.deleted_at IS NULL
       AND a.started_at > pg_catalog.now() - interval '2 hours'
  )
$$;

-- Notas fiscais: a plataforma não emite, consulta, cancela, corrige nem inutiliza em nome do cliente.
-- Passa só o reenvio: o pedido dela ao caixa e o resultado da tentativa que ela mesma começou.
CREATE OR REPLACE FUNCTION app.block_platform_fiscal() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  -- O que o resultado do reenvio grava na nota (app.fiscal_apply_result) e as colunas de controle.
  result_columns text[] := ARRAY['status', 'protocol', 'authorized_at', 'xml', 'status_code', 'reason', 'resend_attempted_at',
    'resend_status', 'resend_message', 'alert_dismissed_at', 'updated_at', 'version', 'updated_by', 'trace_id'];
BEGIN
  IF NOT app.is_platform_support() THEN
    RETURN NEW;
  END IF;
  IF TG_TABLE_NAME = 'nfce_resend_request' AND TG_OP = 'INSERT' THEN
    IF NEW.requested_by = app.current_user_id() AND NEW.status = 'pending' AND NEW.economic_group_id = app.current_user_group()
       AND app.platform_entry_open() THEN
      RETURN NEW;
    END IF;
  ELSIF TG_TABLE_NAME = 'fiscal_document' AND TG_OP = 'UPDATE' THEN
    IF NEW.status IN ('pending', 'contingency', 'rejected', 'authorized')
       AND (NEW.alert_dismissed_at IS NULL OR NEW.alert_dismissed_at = OLD.alert_dismissed_at)
       AND pg_catalog.to_jsonb(NEW) - result_columns = pg_catalog.to_jsonb(OLD) - result_columns
       AND EXISTS (SELECT 1 FROM public.fiscal_resend_attempt t
                    WHERE t.fiscal_document_id = NEW.id AND t.requested_by = app.current_user_id()
                      AND t.finished_at IS NULL AND t.deleted_at IS NULL) THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION 'A plataforma não emite nem cancela notas fiscais do cliente.' USING ERRCODE = 'FA529', DETAIL = TG_TABLE_NAME;
END;
$$;

CREATE OR REPLACE FUNCTION app.fiscal_action_context(p_document_id uuid, p_action text) RETURNS TABLE (
  id uuid, economic_group_id uuid, branch_id uuid, company_id uuid, sale_id uuid, status text, access_key text, environment smallint,
  series integer, number bigint, protocol text, xml text, authorized_at timestamptz, cnpj text, state text,
  encrypted_pfx bytea, encrypted_password bytea, model text, emission_type smallint
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_doc public.fiscal_document;
  v_sale public.sale;
  v_blocker text;
BEGIN
  SELECT * INTO v_doc FROM public.fiscal_document d WHERE d.id = p_document_id AND d.deleted_at IS NULL;
  IF app.current_user_id() IS NULL THEN
    PERFORM app.require_fiscal_worker();
    IF p_action <> 'resend' THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Rotina só reenvia.';
    END IF;
  ELSIF v_doc.id IS NULL OR v_doc.economic_group_id <> app.current_user_group()
        OR NOT app.has_permission(CASE p_action WHEN 'cancel' THEN 'fiscal.cancel' WHEN 'resend' THEN 'fiscal.void' ELSE 'sales.view' END, v_doc.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('fiscal_document %s.', p_document_id);
  END IF;
  IF v_doc.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('fiscal_document %s.', p_document_id);
  END IF;
  -- A plataforma dentro do cliente só reenvia: consultar, cancelar e marcar como visto ficam com o cliente.
  IF p_action <> 'resend' AND app.is_platform_support() THEN
    RAISE EXCEPTION 'A plataforma não emite nem cancela notas fiscais do cliente.' USING ERRCODE = 'FA529', DETAIL = p_action;
  END IF;
  IF p_action = 'cancel' THEN
    IF v_doc.status <> 'authorized' THEN
      IF v_doc.model = '55' THEN
        RAISE EXCEPTION 'Esta NF-e não está numa situação que permita a operação.' USING ERRCODE = 'FA787', DETAIL = v_doc.status;
      END IF;
      RAISE EXCEPTION 'Esta NFC-e não está numa situação que permita a operação.' USING ERRCODE = 'FA753', DETAIL = v_doc.status;
    END IF;
    IF v_doc.authorized_at < pg_catalog.now() - app.fiscal_cancel_window(v_doc.model) THEN
      IF v_doc.model = '55' THEN
        RAISE EXCEPTION 'O prazo para cancelar esta NF-e já passou.' USING ERRCODE = 'FA786', DETAIL = v_doc.authorized_at::text;
      END IF;
      RAISE EXCEPTION 'O prazo para cancelar esta NFC-e já passou.' USING ERRCODE = 'FA748', DETAIL = v_doc.authorized_at::text;
    END IF;
    SELECT * INTO v_sale FROM public.sale s WHERE s.id = v_doc.sale_id;
    v_blocker := app.sale_cancel_blocker(v_sale);
    IF v_blocker IS NOT NULL THEN
      RAISE EXCEPTION '%', CASE v_blocker
        WHEN 'FA749' THEN 'Esta venda já teve devolução e não pode ser cancelada.'
        WHEN 'FA750' THEN 'Esta venda já entrou numa fatura do convênio e não pode ser cancelada.'
        WHEN 'FA751' THEN 'Esta venda tem controlado já conferido no SNGPC e não pode ser cancelada.'
        ELSE 'Esta venda tem parcela do crediário já paga e não pode ser cancelada.' END
        USING ERRCODE = v_blocker, DETAIL = pg_catalog.format('Venda %s.', v_sale.id);
    END IF;
  ELSIF p_action = 'resend' AND v_doc.status NOT IN ('pending', 'contingency', 'rejected') THEN
    IF v_doc.model = '55' THEN
      RAISE EXCEPTION 'Esta NF-e não está numa situação que permita a operação.' USING ERRCODE = 'FA787', DETAIL = v_doc.status;
    END IF;
    RAISE EXCEPTION 'Esta NFC-e não está numa situação que permita a operação.' USING ERRCODE = 'FA753', DETAIL = v_doc.status;
  ELSIF p_action NOT IN ('cancel', 'resend', 'consult') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = p_action;
  END IF;
  RETURN QUERY
    SELECT v_doc.id, v_doc.economic_group_id, v_doc.branch_id, b.company_id, v_doc.sale_id, v_doc.status, v_doc.access_key, v_doc.environment,
           v_doc.series, v_doc.number, v_doc.protocol, v_doc.xml, v_doc.authorized_at, b.cnpj::text, b.state::text,
           bc.encrypted_pfx, bc.encrypted_password, v_doc.model, v_doc.emission_type
      FROM public.branch b
      LEFT JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
     WHERE b.id = v_doc.branch_id;
END;
$$;

-- ===== Reenvio pela central, uma tentativa por nota de cada vez =====

-- Reserva a nota antes de ir à Sefaz. A reserva vence em 5 minutos (uma ida são até três chamadas de
-- 30 segundos): se a API cair no meio, a nota não fica presa.
CREATE FUNCTION app.fiscal_resend_start(p_document_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_doc public.fiscal_document;
  v_id uuid;
BEGIN
  SELECT * INTO v_doc FROM public.fiscal_document d WHERE d.id = p_document_id AND d.deleted_at IS NULL FOR UPDATE;
  -- Grupo, permissão e situação, já com a nota reservada.
  PERFORM 1 FROM app.fiscal_action_context(p_document_id, 'resend');
  IF app.is_platform_support() AND NOT app.platform_entry_open() THEN
    RAISE EXCEPTION 'A plataforma não emite nem cancela notas fiscais do cliente.' USING ERRCODE = 'FA529', DETAIL = 'Sem entrada aberta para alterar.';
  END IF;
  UPDATE public.fiscal_resend_attempt t SET finished_at = pg_catalog.now(), result = 'expired'
   WHERE t.fiscal_document_id = v_doc.id AND t.finished_at IS NULL AND t.deleted_at IS NULL
     AND t.started_at < pg_catalog.now() - interval '5 minutes';
  IF EXISTS (SELECT 1 FROM public.fiscal_resend_attempt t
              WHERE t.fiscal_document_id = v_doc.id AND t.finished_at IS NULL AND t.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Esta nota já está sendo reenviada.' USING ERRCODE = 'FA395', DETAIL = pg_catalog.format('fiscal_document %s.', v_doc.id);
  END IF;
  INSERT INTO public.fiscal_resend_attempt (economic_group_id, branch_id, fiscal_document_id, requested_by)
  VALUES (v_doc.economic_group_id, v_doc.branch_id, v_doc.id, app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Entrada pública do resultado do reenvio: a rotina (sem usuário) ou quem pode reenviar a nota. Quem
-- começou a tentativa grava o resultado mesmo que a nota tenha mudado no meio (o caixa autorizou antes,
-- por exemplo). "failed": não chegou a ir à Sefaz (sem certificado, UF não atendida); a nota não muda.
CREATE OR REPLACE FUNCTION app.fiscal_resend_result_checked(p_document_id uuid, p_result jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_attempt uuid;
  v_outcome text;
  v_message text := NULLIF(pg_catalog.left(pg_catalog.concat_ws(' ', p_result ->> 'status_code', p_result ->> 'reason'), 500), '');
BEGIN
  IF v_user IS NULL THEN
    PERFORM app.require_fiscal_worker();
  END IF;
  SELECT t.id INTO v_attempt FROM public.fiscal_resend_attempt t
   WHERE t.fiscal_document_id = p_document_id AND t.requested_by IS NOT DISTINCT FROM v_user
     AND t.finished_at IS NULL AND t.deleted_at IS NULL FOR UPDATE;
  IF v_attempt IS NULL AND v_user IS NOT NULL THEN
    PERFORM 1 FROM app.fiscal_action_context(p_document_id, 'resend');
  END IF;
  IF p_result ->> 'kind' = 'failed' AND v_attempt IS NOT NULL THEN
    -- Se a rotina já tinha marcado a nota nesta rodada, ela volta para a próxima.
    UPDATE public.fiscal_document d SET resend_status = 'unavailable', resend_message = v_message
     WHERE d.id = p_document_id AND d.resend_attempted_at IS NOT NULL AND d.resend_status IS NULL
       AND d.status IN ('pending', 'contingency');
    v_outcome := 'failed';
  ELSE
    v_outcome := app.fiscal_apply_result(p_document_id, p_result);
  END IF;
  -- Por último: enquanto a tentativa está aberta é que a plataforma pode gravar o resultado na nota.
  UPDATE public.fiscal_resend_attempt t
     SET finished_at = pg_catalog.now(), message = CASE WHEN v_outcome = 'authorized' THEN NULL ELSE v_message END,
         result = CASE v_outcome WHEN 'authorized' THEN 'authorized' WHEN 'rejected' THEN 'refused' WHEN 'unavailable' THEN 'unavailable' ELSE 'failed' END
   WHERE t.id = v_attempt;
  RETURN v_outcome;
END;
$$;

-- Auditoria da venda: cada reenvio pela central, com quem pediu.
CREATE OR REPLACE FUNCTION app.sale_audit(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH s AS (
    SELECT s.* FROM public.sale s
     WHERE s.id = p_sale_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
       AND s.economic_group_id = app.current_user_group()
       AND app.has_permission('sales.view', s.branch_id)
  ), events (at, kind, data) AS (
    SELECT s.sold_at, 'sold', pg_catalog.jsonb_build_object('operator', u.name) FROM s JOIN public.user_account u ON u.id = s.sold_by
    UNION ALL
    SELECT s.created_at, 'received', '{}'::jsonb FROM s
    UNION ALL
    SELECT a.created_at, 'alert', pg_catalog.jsonb_build_object('alert', a.kind, 'line', i.line, 'detail', a.detail)
      FROM s JOIN public.sale_alert a ON a.sale_id = s.id AND a.deleted_at IS NULL
      LEFT JOIN public.sale_item i ON i.id = a.sale_item_id
    UNION ALL
    SELECT s.nfce_pending_at, 'nfce_pending', pg_catalog.jsonb_build_object('code', s.nfce_pending_code, 'detail', s.nfce_pending_detail)
      FROM s WHERE s.nfce_pending_at IS NOT NULL
    UNION ALL
    SELECT d.emitted_at, 'nfce_emitted', pg_catalog.jsonb_build_object(
             'model', d.model, 'series', d.series, 'number', d.number, 'environment', d.environment,
             'contingency', d.emission_type <> 1)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
    UNION ALL
    SELECT d.authorized_at, 'nfce_authorized', pg_catalog.jsonb_build_object('model', d.model, 'protocol', d.protocol)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.authorized_at IS NOT NULL
    UNION ALL
    SELECT d.updated_at, 'nfce_status', pg_catalog.jsonb_build_object(
             'model', d.model, 'status', d.status, 'status_code', d.status_code, 'reason', d.reason)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.status IN ('rejected', 'pending', 'contingency')
    UNION ALL
    SELECT d.resend_attempted_at, 'nfce_resend', pg_catalog.jsonb_build_object(
             'status', d.resend_status, 'message', d.resend_message, 'attempts', d.resend_attempts)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.resend_attempted_at IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.fiscal_resend_attempt t WHERE t.fiscal_document_id = d.id AND t.deleted_at IS NULL)
    UNION ALL
    -- Cada reenvio pela central, com quem pediu (sem ninguém: a rotina automática).
    SELECT COALESCE(t.finished_at, t.started_at), 'nfce_resend', pg_catalog.jsonb_build_object(
             'status', t.result, 'message', t.message, 'by', u.name, 'automatic', t.requested_by IS NULL)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
      JOIN public.fiscal_resend_attempt t ON t.fiscal_document_id = d.id AND t.deleted_at IS NULL
      LEFT JOIN public.user_account u ON u.id = t.requested_by
    UNION ALL
    SELECT d.updated_at, 'nfce_canceled', pg_catalog.jsonb_build_object('model', d.model, 'note', d.cancel_note)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.status = 'canceled'
    UNION ALL
    SELECT dl.created_at, 'delivery', pg_catalog.jsonb_build_object('mode', dl.mode, 'on_delivery', dl.payment_on_delivery)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
    UNION ALL
    SELECT dl.sent_at, 'delivery_sent', pg_catalog.jsonb_build_object('external_id', dl.external_id)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.sent_at IS NOT NULL
    UNION ALL
    SELECT dl.updated_at, 'delivery_error', pg_catalog.jsonb_build_object('status', dl.status, 'error', dl.last_error, 'attempts', dl.attempts)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.last_error IS NOT NULL AND dl.status NOT IN ('sent', 'cancel_sent')
    UNION ALL
    SELECT dl.flow_status_at, 'flow_status', pg_catalog.jsonb_build_object(
             'status', dl.flow_status, 'route', dl.route_code, 'driver', dl.driver_name)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.flow_status_at IS NOT NULL
    UNION ALL
    SELECT dl.accepted_sent_at, 'flow_accepted', '{}'::jsonb
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.accepted_sent_at IS NOT NULL
    UNION ALL
    SELECT dl.finished_sent_at, 'flow_finished', '{}'::jsonb
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.finished_sent_at IS NOT NULL
    UNION ALL
    SELECT dl.updated_at, 'flow_notice_error', pg_catalog.jsonb_build_object('error', dl.notice_error)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.notice_error IS NOT NULL
    UNION ALL
    SELECT dl.settled_at, 'delivery_settled', pg_catalog.jsonb_build_object('by', u.name)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
      LEFT JOIN public.user_account u ON u.id = dl.settled_by
     WHERE dl.settled_at IS NOT NULL
    UNION ALL
    SELECT COALESCE(e.sent_at, e.created_at), 'email', pg_catalog.jsonb_build_object(
             'status', e.status, 'kind', e.kind, 'to', app.mask_email(e.sent_to), 'skip_reason', e.skip_reason, 'error', e.last_error)
      FROM s JOIN public.sale_email e ON e.sale_id = s.id AND e.deleted_at IS NULL
    UNION ALL
    SELECT r.requested_at, 'nfce_resend_requested', pg_catalog.jsonb_build_object('by', u.name)
      FROM s JOIN public.nfce_resend_request r ON r.sale_id = s.id AND r.deleted_at IS NULL
      JOIN public.user_account u ON u.id = r.requested_by
    UNION ALL
    SELECT r.finished_at, 'nfce_resend_result', pg_catalog.jsonb_build_object(
             'status', r.status, 'code', r.result_code, 'detail', r.result_detail)
      FROM s JOIN public.nfce_resend_request r ON r.sale_id = s.id AND r.deleted_at IS NULL
     WHERE r.finished_at IS NOT NULL
    UNION ALL
    SELECT e.occurred_at, 'checkout_' || e.kind, pg_catalog.jsonb_build_object(
             'by', u.name, 'product', p.display_name, 'product_code', p.code, 'quantity', e.quantity)
      FROM s JOIN public.sale_checkout_event e ON e.sale_id = s.id AND e.deleted_at IS NULL
      JOIN public.user_account u ON u.id = e.user_id
      LEFT JOIN public.product p ON p.id = e.product_id
    UNION ALL
    SELECT s.canceled_at, 'canceled', pg_catalog.jsonb_build_object('reason', s.cancel_reason, 'by', u.name)
      FROM s LEFT JOIN public.user_account u ON u.id = s.canceled_by
     WHERE s.canceled_at IS NOT NULL
    UNION ALL
    SELECT r.returned_at, 'return', pg_catalog.jsonb_build_object('code', r.code, 'total', r.total, 'destination', r.destination)
      FROM s JOIN public.sale_return r ON r.sale_id = s.id AND r.deleted_at IS NULL
  )
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM s) THEN NULL ELSE COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('at', e.at, 'kind', e.kind, 'data', e.data)
                                ORDER BY e.at, e.kind)
      FROM events e WHERE e.at IS NOT NULL
  ), '[]'::jsonb) END
$$;

-- ===== Vários pedidos ao caixa de uma vez =====

-- Até 200 vendas. Cada uma com o seu resultado: a que não pode (já autorizada, já pedida, sem
-- permissão, de outro cliente) volta com o código e não derruba as outras.
CREATE FUNCTION app.request_nfce_resend_many(p_sale_ids uuid[])
RETURNS TABLE (sale_id uuid, sale_code text, request_id uuid, error_code text)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_constraint text;
BEGIN
  IF COALESCE(pg_catalog.cardinality(p_sale_ids), 0) NOT BETWEEN 1 AND 200 OR pg_catalog.array_position(p_sale_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'De 1 a 200 vendas.';
  END IF;
  -- Sempre na mesma ordem (filial e venda), para dois lotes ao mesmo tempo não se travarem.
  FOR sale_id, sale_code IN
    SELECT i.id, CASE WHEN app.has_permission('sales.view', s.branch_id) THEN s.code END
      FROM (SELECT DISTINCT u.id FROM pg_catalog.unnest(p_sale_ids) AS u(id)) i
      LEFT JOIN public.sale s ON s.id = i.id AND s.economic_group_id = app.current_user_group()
     ORDER BY s.branch_id, i.id
  LOOP
    request_id := NULL;
    error_code := NULL;
    BEGIN
      request_id := app.request_nfce_resend(sale_id);
    EXCEPTION
      WHEN unique_violation THEN
        GET STACKED DIAGNOSTICS v_constraint = CONSTRAINT_NAME;
        IF v_constraint <> 'nfce_resend_request_open_key' THEN
          RAISE;
        END IF;
        error_code := 'FA697';
      WHEN SQLSTATE 'FA002' OR SQLSTATE 'FA006' OR SQLSTATE 'FA696' THEN
        error_code := SQLSTATE;
    END;
    RETURN NEXT;
  END LOOP;
END;
$$;

-- ===== Listas =====

DROP FUNCTION app.list_sales(uuid, date, date, text);
CREATE FUNCTION app.list_sales(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_situation text DEFAULT NULL::text,
  p_fiscal text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code text, branch_id uuid, branch_name text, terminal_name text, sold_at timestamp with time zone, operator_name text, customer_name text, total numeric, item_count integer, payment_methods text[], fiscal_status text, alert_count integer, situation text, can_resend boolean, resend_requested boolean)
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
         EXISTS (SELECT 1 FROM public.nfce_resend_request r WHERE r.sale_id = page.id AND r.status = 'pending' AND r.deleted_at IS NULL)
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
  ) AS listed
   WHERE p_situation IS NULL OR listed.situation = p_situation
   ORDER BY listed.sold_at DESC, listed.id DESC
   LIMIT 500
  ) AS page
   ORDER BY page.sold_at DESC, page.id DESC
$function$;

-- A lista de notas diz quais a pessoa pode reenviar (situação e permissão na filial da nota).
DROP FUNCTION app.list_fiscal_documents(uuid, date, date, text, boolean);
CREATE FUNCTION app.list_fiscal_documents(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_status text DEFAULT NULL::text, p_alerts boolean DEFAULT false)
 RETURNS TABLE(id uuid, sale_id uuid, sale_code text, branch_id uuid, branch_name text, terminal_name text, model text, series integer, number bigint, access_key text, environment smallint, emission_type smallint, status text, status_code text, reason text, emitted_at timestamp with time zone, authorized_at timestamp with time zone, total numeric, resend_attempted_at timestamp with time zone, resend_status text, resend_message text, alert boolean, cancel_note text, cancelable_until timestamp with time zone, can_resend boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT d.id, d.sale_id, s.code, d.branch_id, b.name, t.name, d.model, d.series, d.number, d.access_key, d.environment, d.emission_type,
         d.status, d.status_code, d.reason, d.emitted_at, d.authorized_at, s.total, d.resend_attempted_at, d.resend_status,
         d.resend_message,
         ((d.resend_status = 'refused' AND d.status IN ('rejected', 'pending', 'contingency')) OR d.cancel_note IS NOT NULL) AND d.alert_dismissed_at IS NULL,
         d.cancel_note,
         CASE WHEN d.status = 'authorized' AND d.authorized_at > pg_catalog.now() - app.fiscal_cancel_window(d.model)
              THEN d.authorized_at + app.fiscal_cancel_window(d.model) END,
         d.status IN ('pending', 'contingency', 'rejected') AND d.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.void'))::uuid[])
    FROM public.fiscal_document d
    JOIN public.sale s ON s.id = d.sale_id
    JOIN public.branch b ON b.id = d.branch_id
    JOIN public.terminal t ON t.id = d.terminal_id
   WHERE d.deleted_at IS NULL AND d.economic_group_id = (SELECT app.current_user_group())
     AND d.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR d.branch_id = p_branch_id)
     AND (p_status IS NULL OR d.status = p_status)
     AND (NOT p_alerts OR (((d.resend_status = 'refused' AND d.status IN ('rejected', 'pending', 'contingency')) OR d.cancel_note IS NOT NULL) AND d.alert_dismissed_at IS NULL))
     AND (p_from IS NULL OR d.emitted_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR d.emitted_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY d.emitted_at DESC, d.id DESC
   LIMIT 500
$function$;

REVOKE ALL ON FUNCTION app.platform_entry_open(), app.fiscal_resend_start(uuid), app.request_nfce_resend_many(uuid[]),
  app.list_sales(uuid, date, date, text, text), app.list_fiscal_documents(uuid, date, date, text, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.fiscal_resend_start(uuid), app.request_nfce_resend_many(uuid[]),
  app.list_sales(uuid, date, date, text, text), app.list_fiscal_documents(uuid, date, date, text, boolean) TO farmaerp_app;
