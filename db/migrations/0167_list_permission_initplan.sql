-- Up Migration

-- Desempenho das listagens. A 0166 tirou das regras de acesso (RLS) a conferência de permissão
-- linha a linha; as funções de listagem, que leem as tabelas direto (SECURITY DEFINER), ainda
-- chamavam app.has_permission(código, filial) para cada linha lida, e cada chamada é uma consulta.
-- Numa rede com muitas vendas, a tela esperava segundos só nessa conferência.
--
-- Aqui as 27 listagens que percorrem muitas linhas passam a usar a mesma forma das regras de acesso:
--
--   app.has_permission('x', t.branch_id)
--     vira
--   t.branch_id = ANY ((SELECT app.permitted_branch_ids('x'))::uuid[])
--
-- calculada uma vez por consulta. Em todas elas a filial da linha é obrigatória, então o resultado é
-- o mesmo (o teste permission-initplan compara as duas formas para todo usuário, permissão e filial;
-- o teste list-permission-initplan compara cada listagem com a forma anterior).
-- app.current_user_group() e app.allowed_branch_ids() ganham o (SELECT ...) pelo mesmo motivo.
--
-- As funções abaixo foram geradas a partir do texto atual de cada uma no catálogo, trocando só essas
-- chamadas; assinatura, retorno e o resto do corpo não mudam. Funções que conferem um registro só
-- (detalhe, gravação) continuam com app.has_permission: lá a chamada acontece uma vez.

CREATE OR REPLACE FUNCTION app.list_sales(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_situation text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code text, branch_id uuid, branch_name text, terminal_name text, sold_at timestamp with time zone, operator_name text, customer_name text, total numeric, item_count integer, payment_methods text[], fiscal_status text, alert_count integer, situation text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
  ) AS listed
   WHERE p_situation IS NULL OR listed.situation = p_situation
   ORDER BY listed.sold_at DESC, listed.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_returns(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_destination text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code text, branch_name text, terminal_name text, returned_at timestamp with time zone, sale_id uuid, sale_code text, operator_name text, authorized_by_name text, customer_name text, reason text, destination text, total numeric, paid boolean, credit_used numeric, agreement_name text, item_count integer, alert boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT r.id, r.code, b.name, t.name, r.returned_at, s.id, s.code, uo.name, ua.name, c.name, r.reason, r.destination, r.total,
         r.paid_movement_id IS NOT NULL,
         CASE WHEN r.destination = 'credit' THEN app.return_credit_used(r.id) END,
         CASE WHEN r.destination = 'agreement' THEN (
           SELECT a.name FROM public.sale_payment p JOIN public.agreement a ON a.id = p.agreement_id
            WHERE p.sale_id = r.sale_id AND p.method = 'agreement' AND p.deleted_at IS NULL
            ORDER BY p.created_at LIMIT 1
         ) END,
         (SELECT pg_catalog.count(*)::integer FROM public.sale_return_item i WHERE i.sale_return_id = r.id AND i.deleted_at IS NULL),
         EXISTS (
           SELECT 1 FROM public.sale_alert al
            WHERE al.sale_id = r.sale_id AND al.kind = 'return_permission' AND al.detail ->> 'return_code' = r.code AND al.deleted_at IS NULL
         )
    FROM public.sale_return r
    JOIN public.branch b ON b.id = r.branch_id
    JOIN public.terminal t ON t.id = r.terminal_id
    JOIN public.sale s ON s.id = r.sale_id
    JOIN public.user_account uo ON uo.id = r.operator_id
    LEFT JOIN public.user_account ua ON ua.id = r.authorized_by
    LEFT JOIN public.customer c ON c.id = r.customer_id
   WHERE r.deleted_at IS NULL
     AND r.economic_group_id = (SELECT app.current_user_group())
     AND r.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
     AND (p_destination IS NULL OR r.destination = p_destination)
     AND (p_from IS NULL OR r.returned_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR r.returned_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY r.returned_at DESC, r.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_quotes(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_status text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code text, branch_id uuid, branch_name text, terminal_name text, seller_name text, customer_name text, card_number integer, status text, quoted_at timestamp with time zone, expires_at timestamp with time zone, total numeric, item_count integer, sale_id uuid, sale_code text, source text, fulfillment text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
     AND q.economic_group_id = (SELECT app.current_user_group())
     AND q.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR q.branch_id = p_branch_id)
     AND (p_status IS NULL OR app.quote_status_now(q.status, q.expires_at) = p_status)
     AND (p_from IS NULL OR q.quoted_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR q.quoted_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY q.quoted_at DESC, q.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_cash_sessions(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_status text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, terminal_name text, opened_by_name text, opened_at timestamp with time zone, closed_by_name text, closed_at timestamp with time zone, status text, opening_float numeric, sale_count integer, sales_total numeric, withdrawals numeric, supplies numeric, counted_total numeric, difference_total numeric, alert_count integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT cs.id, cs.branch_id, b.name, t.name, uo.name, cs.opened_at, uc.name, cs.closed_at, cs.status, cs.opening_float,
         (SELECT pg_catalog.count(*)::integer FROM public.sale s WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL),
         COALESCE((SELECT pg_catalog.sum(s.total) FROM public.sale s WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL), 0),
         COALESCE((SELECT pg_catalog.sum(m.amount) FROM public.cash_movement m
                    WHERE m.cash_session_id = cs.id AND m.deleted_at IS NULL AND m.kind = 'withdrawal'), 0),
         COALESCE((SELECT pg_catalog.sum(m.amount) FROM public.cash_movement m
                    WHERE m.cash_session_id = cs.id AND m.deleted_at IS NULL AND m.kind = 'supply'), 0),
         (SELECT pg_catalog.sum(c.counted) FROM public.cash_session_count c WHERE c.cash_session_id = cs.id AND c.deleted_at IS NULL),
         (SELECT pg_catalog.sum(c.difference) FROM public.cash_session_count c WHERE c.cash_session_id = cs.id AND c.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.cash_alert a WHERE a.cash_session_id = cs.id AND a.deleted_at IS NULL)
    FROM public.cash_session cs
    JOIN public.branch b ON b.id = cs.branch_id
    JOIN public.terminal t ON t.id = cs.terminal_id
    JOIN public.user_account uo ON uo.id = cs.opened_by
    LEFT JOIN public.user_account uc ON uc.id = cs.closed_by
   WHERE cs.deleted_at IS NULL
     AND cs.economic_group_id = (SELECT app.current_user_group())
     AND cs.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR cs.branch_id = p_branch_id)
     AND (p_status IS NULL OR cs.status = p_status)
     AND (p_from IS NULL OR cs.opened_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR cs.opened_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY cs.opened_at DESC, cs.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_fiscal_documents(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_status text DEFAULT NULL::text, p_alerts boolean DEFAULT false)
 RETURNS TABLE(id uuid, sale_id uuid, sale_code text, branch_id uuid, branch_name text, terminal_name text, model text, series integer, number bigint, access_key text, environment smallint, emission_type smallint, status text, status_code text, reason text, emitted_at timestamp with time zone, authorized_at timestamp with time zone, total numeric, resend_attempted_at timestamp with time zone, resend_status text, resend_message text, alert boolean, cancel_note text, cancelable_until timestamp with time zone)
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
              THEN d.authorized_at + app.fiscal_cancel_window(d.model) END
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

CREATE OR REPLACE FUNCTION app.list_fiscal_voids(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_name text, series integer, first_number bigint, last_number bigint, reason text, protocol text, voided_at timestamp with time zone, requested_by_name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT v.id, b.name, v.series, v.first_number, v.last_number, v.reason, v.protocol, v.voided_at, u.name
    FROM public.fiscal_number_void v
    JOIN public.branch b ON b.id = v.branch_id
    LEFT JOIN public.user_account u ON u.id = v.requested_by
   WHERE v.deleted_at IS NULL AND v.economic_group_id = (SELECT app.current_user_group())
     AND v.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR v.branch_id = p_branch_id)
   ORDER BY v.voided_at DESC
   LIMIT 200
$function$;

CREATE OR REPLACE FUNCTION app.list_imported_sales(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_customer_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, model text, series integer, number bigint, emitted_at timestamp with time zone, customer_id uuid, customer_name text, total numeric, item_count integer, payment_methods text[], canceled_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id, s.branch_id, b.name, s.model, s.series, s.number, s.emitted_at, s.customer_id, c.name, s.total,
         (SELECT pg_catalog.count(*)::integer FROM public.imported_sale_item i WHERE i.imported_sale_id = s.id AND i.deleted_at IS NULL),
         ARRAY(SELECT DISTINCT p.method FROM public.imported_sale_payment p
                WHERE p.imported_sale_id = s.id AND p.deleted_at IS NULL ORDER BY 1),
         s.canceled_at
    FROM public.imported_sale s
    JOIN public.branch b ON b.id = s.branch_id
    LEFT JOIN public.customer c ON c.id = s.customer_id
   WHERE s.deleted_at IS NULL
     AND s.economic_group_id = (SELECT app.current_user_group())
     AND s.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
     AND (p_customer_id IS NULL OR s.customer_id = p_customer_id)
     AND (p_from IS NULL OR s.emitted_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR s.emitted_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY s.emitted_at DESC, s.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_controlled_dispensings(p_status text DEFAULT NULL::text, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date)
 RETURNS TABLE(id uuid, sale_id uuid, sale_code text, sold_at timestamp with time zone, branch_name text, product_code bigint, product_name text, controlled_class text, batch_number text, quantity numeric, status text, pending_reason text, prescription_type text, prescription_number text, prescription_date date, prescriber text, buyer_name text, buyer_document_masked text, pharmacist_name text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT d.id, s.id, s.code, s.sold_at, b.name, p.code, p.display_name, d.controlled_class, pb.batch_number, d.quantity,
         d.status, d.pending_reason, d.prescription_type, d.prescription_number, d.prescription_date,
         CASE WHEN d.prescriber_name IS NOT NULL
              THEN d.prescriber_name || ' · ' || d.prescriber_council || ' ' || d.prescriber_number || '/' || d.prescriber_state END,
         d.buyer_name,
         CASE WHEN d.buyer_document IS NOT NULL
              THEN pg_catalog.repeat('*', GREATEST(pg_catalog.length(d.buyer_document) - 3, 0)) || pg_catalog.right(d.buyer_document, 3) END,
         u.name
    FROM public.controlled_dispensing d
    JOIN public.sale s ON s.id = d.sale_id
    JOIN public.branch b ON b.id = d.branch_id
    JOIN public.product p ON p.id = d.product_id
    JOIN public.user_account u ON u.id = d.pharmacist_id
    LEFT JOIN public.product_batch pb ON pb.id = d.batch_id
   WHERE d.deleted_at IS NULL
     AND d.economic_group_id = (SELECT app.current_user_group())
     AND d.branch_id = ANY ((SELECT app.permitted_branch_ids('controlled.view'))::uuid[])
     AND (p_status IS NULL OR d.status = p_status)
     AND (p_from IS NULL OR s.sold_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR s.sold_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
   ORDER BY s.sold_at DESC, d.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_pdv_auth_events(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_only_alerts boolean DEFAULT false)
 RETURNS TABLE(id uuid, occurred_at timestamp with time zone, branch_name text, terminal_name text, user_id uuid, user_code integer, user_name text, event text, purpose text, method text, authorized_by_name text, alert text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT e.id, e.occurred_at, b.name, t.name, u.id, u.code, u.name, e.event, e.purpose, e.method, a.name, e.alert
    FROM public.pdv_auth_event e
    JOIN public.branch b ON b.id = e.branch_id
    JOIN public.terminal t ON t.id = e.terminal_id
    JOIN public.user_account u ON u.id = e.user_id
    LEFT JOIN public.user_account a ON a.id = e.authorized_by
   WHERE e.deleted_at IS NULL
     AND e.economic_group_id = (SELECT app.current_user_group())
     AND e.branch_id = ANY ((SELECT app.permitted_branch_ids('users.view'))::uuid[])
     AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
     AND (p_from IS NULL OR e.occurred_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR e.occurred_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (NOT COALESCE(p_only_alerts, false) OR e.alert IS NOT NULL)
   ORDER BY e.occurred_at DESC, e.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_purchase_summaries(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, access_key text, emitter_document text, emitter_name text, issued_at timestamp with time zone, total numeric, situation smallint, awareness_at timestamp with time zone, awareness_by_name text, can_manage boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id, s.branch_id, b.name, s.access_key, s.emitter_document, s.emitter_name, s.issued_at, s.total, s.situation,
         s.awareness_at, u.name, s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[])
    FROM public.purchase_invoice_summary s
    JOIN public.branch b ON b.id = s.branch_id
    LEFT JOIN public.user_account u ON u.id = s.awareness_by
   WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
     AND s.operation_type = 1
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
     AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
   ORDER BY s.issued_at DESC, s.id DESC
   LIMIT 200
$function$;

CREATE OR REPLACE FUNCTION app.list_stock_counts(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, kind text, status text, cutoff_at timestamp with time zone, note text, item_count integer, totals jsonb, created_at timestamp with time zone, created_by_name text, applied_at timestamp with time zone, applied_by_name text, can_change boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT c.id, c.branch_id, b.name, c.kind, c.status, c.cutoff_at, c.note,
         (SELECT pg_catalog.count(*)::integer FROM public.stock_count_item i WHERE i.count_id = c.id AND i.deleted_at IS NULL),
         c.totals, c.created_at, cu.name, c.applied_at, au.name,
         c.status = 'counting' AND c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.opening'))::uuid[])
    FROM public.stock_count c
    JOIN public.branch b ON b.id = c.branch_id
    LEFT JOIN public.user_account cu ON cu.id = c.created_by
    LEFT JOIN public.user_account au ON au.id = c.applied_by
   WHERE c.deleted_at IS NULL AND c.economic_group_id = (SELECT app.current_user_group())
     AND (c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.opening'))::uuid[]) OR c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.view'))::uuid[]))
     AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
   ORDER BY c.created_at DESC
   LIMIT 100
$function$;

CREATE OR REPLACE FUNCTION app.list_supervisor_releases(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_action text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, created_at timestamp with time zone, branch_id uuid, branch_name text, action text, limit_name text, unit text, value numeric, requester_limit numeric, releaser_limit numeric, requested_by_name text, released_by_name text, reason text, reference_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT * FROM (
    SELECT sr.id, sr.created_at, sr.branch_id, b.name, sr.action, t.name, t.unit, sr.value, sr.requester_limit,
           sr.releaser_limit, req.name, rel.name, sr.reason, sr.reference_id
      FROM public.supervisor_release sr
      JOIN public.branch b ON b.id = sr.branch_id
      JOIN public.limit_type t ON t.id = sr.limit_type_id
      JOIN public.user_account req ON req.id = sr.requested_by
      JOIN public.user_account rel ON rel.id = sr.released_by
     WHERE sr.economic_group_id = (SELECT app.current_user_group()) AND sr.deleted_at IS NULL
    UNION ALL
    SELECT cr.id, cr.created_at, cr.branch_id, b.name, 'purchases.cost', 'Custo da nota de compra', 'money',
           cr.entry_cost, cr.average_cost, NULL, NULL, rel.name, cr.reason, it.invoice_id
      FROM public.purchase_invoice_item_cost_release cr
      JOIN public.purchase_invoice_item it ON it.id = cr.item_id
      JOIN public.branch b ON b.id = cr.branch_id
      JOIN public.user_account rel ON rel.id = cr.released_by
     WHERE cr.economic_group_id = (SELECT app.current_user_group())
  ) AS releases (id, created_at, branch_id, branch_name, action, limit_name, unit, value, requester_limit,
                 releaser_limit, requested_by_name, released_by_name, reason, reference_id)
   WHERE releases.branch_id = ANY ((SELECT app.permitted_branch_ids('releases.view'))::uuid[])
     AND (p_branch_id IS NULL OR releases.branch_id = p_branch_id)
     AND (p_from IS NULL OR releases.created_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR releases.created_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_action IS NULL OR releases.action = p_action)
   ORDER BY releases.created_at DESC, releases.id DESC
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.list_sync_conflicts(p_status text DEFAULT 'open'::text, p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, terminal_id uuid, terminal_name text, kind text, error_code text, detail text, payload jsonb, status text, created_at timestamp with time zone, resolved_at timestamp with time zone, resolved_by_name text, resolution_note text, can_resolve boolean, last_retry_at timestamp with time zone, last_retry_by_name text, last_retry_code text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT c.id, c.branch_id, b.name, c.terminal_id, t.name, c.kind, c.error_code, c.detail,
         -- O modelo do rosto é dado biométrico: não sai na lista.
         CASE WHEN c.payload ? 'template' THEN c.payload || '{"template": "(oculto)"}'::jsonb ELSE c.payload END,
         c.status, c.created_at, c.resolved_at, u.name, c.resolution_note, c.branch_id = ANY ((SELECT app.permitted_branch_ids('sync.resolve'))::uuid[]),
         c.last_retry_at, rb.name, c.last_retry_code
    FROM public.sync_conflict c
    JOIN public.branch b ON b.id = c.branch_id
    JOIN public.terminal t ON t.id = c.terminal_id
    LEFT JOIN public.user_account u ON u.id = c.resolved_by
    LEFT JOIN public.user_account rb ON rb.id = c.last_retry_by
   WHERE c.deleted_at IS NULL
     AND c.economic_group_id = (SELECT app.current_user_group())
     AND c.branch_id = ANY ((SELECT app.permitted_branch_ids('sync.view'))::uuid[])
     AND (p_status IS NULL OR c.status = p_status)
     AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
   ORDER BY c.created_at DESC, c.id DESC
   LIMIT 200
$function$;

CREATE OR REPLACE FUNCTION app.customer_abc_curves(p_customer_id uuid)
 RETURNS TABLE(branch_id uuid, branch_name text, curve text, sales_count integer, calculated_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT b.id, b.name, a.curve, a.sales_count, a.calculated_at
    FROM public.customer_abc a
    JOIN public.branch b ON b.id = a.branch_id
   WHERE a.customer_id = p_customer_id AND a.deleted_at IS NULL
     AND a.economic_group_id = (SELECT app.current_user_group()) AND a.branch_id = ANY ((SELECT app.permitted_branch_ids('customers.view'))::uuid[])
   ORDER BY b.name
$function$;

CREATE OR REPLACE FUNCTION app.fiscal_number_gaps(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(branch_id uuid, branch_name text, terminal_id uuid, terminal_name text, series integer, first_number bigint, last_number bigint, quantity bigint, rejected integer, safe boolean, voiding_available boolean)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH series_range AS (
    SELECT fs.terminal_id, t.branch_id, t.name AS terminal_name, fs.series, fs.last_used_number,
           (SELECT pg_catalog.min(d.number) FROM public.fiscal_document d
             WHERE d.branch_id = t.branch_id AND d.model = '65' AND d.series = fs.series AND d.deleted_at IS NULL) AS first_seen
      FROM public.terminal_fiscal_series fs
      JOIN public.terminal t ON t.id = fs.terminal_id
     WHERE fs.model = '65' AND fs.deleted_at IS NULL AND fs.last_used_number IS NOT NULL
       AND fs.economic_group_id = (SELECT app.current_user_group())
       AND (t.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.void'))::uuid[]) OR t.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]))
       AND (p_branch_id IS NULL OR t.branch_id = p_branch_id)
  ),
  missing AS (
    SELECT r.*, n.n
      FROM series_range r
      CROSS JOIN LATERAL pg_catalog.generate_series(r.first_seen, r.last_used_number) AS n(n)
     WHERE r.first_seen IS NOT NULL AND r.last_used_number - r.first_seen < 200000
       AND NOT EXISTS (
         SELECT 1 FROM public.fiscal_document d
          WHERE d.branch_id = r.branch_id AND d.model = '65' AND d.series = r.series AND d.number = n.n
            AND d.status <> 'rejected' AND d.deleted_at IS NULL)
       AND NOT EXISTS (
         SELECT 1 FROM public.fiscal_number_void v
          WHERE v.branch_id = r.branch_id AND v.model = '65' AND v.series = r.series AND n.n BETWEEN v.first_number AND v.last_number
            AND v.deleted_at IS NULL)
  ),
  islands AS (
    SELECT m.*, m.n - pg_catalog.row_number() OVER (PARTITION BY m.terminal_id, m.series ORDER BY m.n) AS island FROM missing m
  )
  SELECT i.branch_id, b.name, i.terminal_id, i.terminal_name, i.series, pg_catalog.min(i.n), pg_catalog.max(i.n), pg_catalog.count(*),
         (SELECT pg_catalog.count(*)::integer FROM public.fiscal_document d
           WHERE d.branch_id = i.branch_id AND d.model = '65' AND d.series = i.series AND d.status = 'rejected' AND d.deleted_at IS NULL
             AND d.number BETWEEN pg_catalog.min(i.n) AND pg_catalog.max(i.n)),
         COALESCE((SELECT ts.outbox_pending = 0 FROM public.terminal_status ts WHERE ts.terminal_id = i.terminal_id), false),
         NOT app.state_voiding_disabled(b.state::text)
    FROM islands i JOIN public.branch b ON b.id = i.branch_id
   GROUP BY i.branch_id, b.name, b.state, i.terminal_id, i.terminal_name, i.series, i.island
   ORDER BY b.name, i.terminal_name, i.series, pg_catalog.min(i.n)
$function$;

CREATE OR REPLACE FUNCTION app.flow_order_rejections(p_days integer DEFAULT 7)
 RETURNS TABLE(branch_id uuid, external_id text, error_code text, error_detail text, received_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT r.branch_id, r.external_id, r.error_code, r.error_detail, r.received_at
    FROM public.flow_order_receipt r
   WHERE r.result = 'rejected' AND r.deleted_at IS NULL
     AND r.received_at >= pg_catalog.now() - pg_catalog.make_interval(days => GREATEST(1, LEAST(COALESCE(p_days, 7), 90)))
     AND r.economic_group_id = (SELECT app.current_user_group())
     AND r.branch_id = ANY ((SELECT app.permitted_branch_ids('flow.manage'))::uuid[])
   ORDER BY r.received_at DESC, r.id DESC
   LIMIT 200
$function$;

CREATE OR REPLACE FUNCTION app.pbm_authorizations(p_from date, p_to date, p_branch_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', a.id, 'branch_name', b.name, 'terminal_name', t.name, 'program_name', p.name,
           'beneficiary', app.pbm_masked_document(a.beneficiary_document), 'external_id', a.external_id, 'status', a.status,
           'list_total', a.list_total, 'pbm_total', a.pbm_total, 'benefit', a.list_total - a.pbm_total,
           'authorized_at', a.authorized_at, 'expires_at', a.expires_at, 'confirmed_at', a.confirmed_at,
           'sale_id', a.sale_id, 'sale_number', s.number, 'undone_at', a.undone_at, 'undo_reason', a.undo_reason,
           -- Confirmada no programa, mas a venda ainda não chegou à central.
           'missing_sale', a.status = 'confirmed' AND s.id IS NULL,
           'items', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                              'product_name', pr.display_name, 'quantity', i.quantity, 'list_price', i.list_price, 'pbm_price', i.pbm_price)
                              ORDER BY pr.display_name, i.id)
                       FROM public.pbm_authorization_item i JOIN public.product pr ON pr.id = i.product_id
                      WHERE i.authorization_id = a.id AND i.deleted_at IS NULL),
           'reversals', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                              'kind', r.kind, 'status', r.status, 'attempts', r.attempts, 'last_error', r.last_error,
                              'done_at', r.done_at, 'return_code', sr.code) ORDER BY r.created_at, r.id)
                       FROM public.pbm_reversal r LEFT JOIN public.sale_return sr ON sr.id = r.sale_return_id
                      WHERE r.authorization_id = a.id AND r.deleted_at IS NULL), '[]'::jsonb))
           ORDER BY a.authorized_at DESC, a.id), '[]'::jsonb)
    FROM public.pbm_authorization a
    JOIN public.branch b ON b.id = a.branch_id
    JOIN public.terminal t ON t.id = a.terminal_id
    JOIN public.pbm_program p ON p.id = a.program_id
    LEFT JOIN public.sale s ON s.id = a.sale_id
   WHERE a.deleted_at IS NULL AND a.economic_group_id = (SELECT app.current_user_group())
     AND a.branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]) AND a.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[])
     AND (p_branch_id IS NULL OR a.branch_id = p_branch_id)
     AND (p_from IS NULL OR a.authorized_at >= (p_from::timestamp AT TIME ZONE 'America/Sao_Paulo'))
     AND (p_to IS NULL OR a.authorized_at < ((p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'))
$function$;

CREATE OR REPLACE FUNCTION app.purchase_corrections(p_all boolean)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT COALESCE(pg_catalog.jsonb_agg(x.doc ORDER BY x.overdue DESC, x.created_at), '[]'::jsonb)
    FROM (
      SELECT c.created_at, app.purchase_correction_overdue(c) AS overdue, pg_catalog.jsonb_build_object(
               'id', c.id, 'invoice_id', c.invoice_id, 'number', i.number, 'series', i.series, 'supplier_name', s.legal_name,
               'branch_name', b.name, 'status', c.status, 'requested_at', c.requested_at, 'request_channel', c.request_channel,
               'overdue', app.purchase_correction_overdue(c), 'created_at', c.created_at,
               'lines', (SELECT pg_catalog.count(*) FROM public.purchase_correction_line l WHERE l.correction_id = c.id AND l.deleted_at IS NULL)) AS doc
        FROM public.purchase_correction c
        JOIN public.purchase_invoice i ON i.id = c.invoice_id
        JOIN public.supplier s ON s.id = c.supplier_id
        JOIN public.branch b ON b.id = c.branch_id
       WHERE c.deleted_at IS NULL AND c.economic_group_id = (SELECT app.current_user_group())
         AND c.branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]) AND c.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
         AND (p_all OR c.status IN ('open', 'requested'))
    ) x
$function$;

CREATE OR REPLACE FUNCTION app.purchase_entry_panel(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH visible AS (
    SELECT i.*,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it WHERE it.invoice_id = i.id AND it.deleted_at IS NULL) AS item_count,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it
             WHERE it.invoice_id = i.id AND it.deleted_at IS NULL AND it.product_id IS NULL) AS pending_count,
           (SELECT k.status FROM public.purchase_checkin k WHERE k.invoice_id = i.id AND k.deleted_at IS NULL) AS checkin_status
      FROM public.purchase_invoice i
     WHERE i.economic_group_id = (SELECT app.current_user_group()) AND i.deleted_at IS NULL
       AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
       AND (i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
       AND (i.status IN ('review', 'not_postable') OR i.created_at > pg_catalog.now() - interval '90 days')
  ), flagged AS (
    SELECT v.*,
           v.status = 'review' AS for_entry,
           pg_catalog.array_remove(ARRAY[
             CASE WHEN v.status = 'review' AND v.pending_count > 0 THEN 'unlinked' END,
             CASE WHEN v.status = 'review' AND v.confirmation IN ('pending', 'unavailable') THEN 'unconfirmed' END,
             CASE WHEN v.status = 'review' AND v.confirmation = 'mismatch' THEN 'mismatch' END,
             CASE WHEN v.cancelled_at IS NOT NULL AND v.status IN ('review', 'posted') THEN 'issuer_cancelled' END,
             CASE WHEN v.status = 'not_postable' THEN 'not_postable' END,
             CASE WHEN v.status = 'review' AND v.checkin_status = 'divergent' THEN 'checkin_divergent' END,
             CASE WHEN v.checkin_status = 'accepted' THEN 'entry_error' END
           ], NULL) AS problems
      FROM visible v
  ), waiting AS (
    SELECT pg_catalog.count(*) AS n FROM public.purchase_invoice_summary s
     WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
       AND s.operation_type = 1 AND s.situation = 1
       AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
       AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
  )
  SELECT pg_catalog.jsonb_build_object(
    'cards', pg_catalog.jsonb_build_object(
      'for_entry', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry),
      'confirmed', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation = 'confirmed'),
      'authorization', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation <> 'confirmed')
                       + (SELECT w.n FROM waiting w),
      'awaiting_summaries', (SELECT w.n FROM waiting w)),
    'problems', (
      SELECT pg_catalog.jsonb_object_agg(code, total) FROM (
        SELECT c.code, (SELECT pg_catalog.count(*) FROM flagged f WHERE c.code = ANY (f.problems)) AS total
          FROM pg_catalog.unnest(ARRAY['unlinked', 'unconfirmed', 'mismatch', 'issuer_cancelled', 'not_postable',
                                       'checkin_divergent', 'entry_error']) AS c(code)
      ) t),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', f.id, 'branch_id', f.branch_id, 'branch_name', b.name, 'supplier_id', f.supplier_id,
               'supplier_name', COALESCE(s.trade_name, s.legal_name, f.emitter_name), 'emitter_cnpj', f.emitter_cnpj,
               'emitter_name', f.emitter_name, 'access_key', f.access_key, 'series', f.series, 'number', f.number,
               'issued_at', f.issued_at, 'authorized_at', f.authorized_at, 'protocol_number', f.protocol_number,
               'operation_type', f.operation_type, 'purpose', f.purpose, 'environment', f.environment,
               'products_total', f.products_total, 'discount_total', f.discount_total, 'freight_total', f.freight_total,
               'insurance_total', f.insurance_total, 'other_total', f.other_total, 'ipi_total', f.ipi_total,
               'st_total', f.st_total, 'invoice_total', f.invoice_total, 'status', f.status,
               'not_postable_reason', f.not_postable_reason, 'source', f.source, 'confirmation', f.confirmation,
               'confirmation_required', f.confirmation_required, 'cancelled_at', f.cancelled_at, 'created_at', f.created_at,
               'item_count', f.item_count, 'pending_count', f.pending_count, 'for_entry', f.for_entry, 'checkin_status', f.checkin_status,
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$function$;

CREATE OR REPLACE FUNCTION app.purchase_key_requests(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, access_key text, status text, awareness_at timestamp with time zone, attempts smallint, last_query_at timestamp with time zone, message text, invoice_id uuid, requested_by_name text, created_at timestamp with time zone, finished_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT r.id, r.branch_id, b.name, r.access_key, r.status, r.awareness_at, r.attempts, r.last_query_at, r.message,
         r.invoice_id, u.name, r.created_at, r.finished_at
    FROM public.purchase_key_request r
    JOIN public.branch b ON b.id = r.branch_id
    LEFT JOIN public.user_account u ON u.id = r.requested_by
   WHERE r.economic_group_id = (SELECT app.current_user_group()) AND r.deleted_at IS NULL
     AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
     AND (r.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR r.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
   ORDER BY r.created_at DESC, r.id DESC
   LIMIT 30
$function$;

CREATE OR REPLACE FUNCTION app.sale_emails(p_sale_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'can_resend', s.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.email'))::uuid[]),
    'consent', s.customer_id IS NOT NULL AND app.purchase_email_consent(s.customer_id),
    'address', app.mask_email((SELECT c.email FROM public.customer c WHERE c.id = s.customer_id AND c.deleted_at IS NULL)),
    'enabled', EXISTS (SELECT 1 FROM public.branch_mail_account a WHERE a.branch_id = s.branch_id AND a.deleted_at IS NULL AND a.send_purchases),
    'emails', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', e.id, 'kind', e.kind, 'status', e.status, 'skip_reason', e.skip_reason, 'attempts', e.attempts,
               'last_error', e.last_error, 'sent_to', e.sent_to, 'sent_at', e.sent_at, 'created_at', e.created_at,
               'requested_by_name', u.name)
               ORDER BY e.created_at DESC, e.id DESC)
        FROM public.sale_email e
        LEFT JOIN public.user_account u ON u.id = e.requested_by
       WHERE e.sale_id = s.id AND e.deleted_at IS NULL
    ), '[]'::jsonb))
    FROM public.sale s
   WHERE s.id = p_sale_id AND s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL
     AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('sales.email'))::uuid[]))
$function$;

CREATE OR REPLACE FUNCTION app.terminal_sync_lag(p_terminal_id uuid)
 RETURNS integer
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT (
    SELECT pg_catalog.count(*)::integer FROM (
      SELECT 1 FROM public.sync_change sc
       WHERE sc.deleted_at IS NULL AND sc.xid >= s.pull_cursor
         AND (sc.economic_group_id IS NULL OR sc.economic_group_id = c.economic_group_id)
         AND (sc.branch_id IS NULL OR sc.branch_id = t.branch_id)
       LIMIT 10001
    ) pending
  )
    FROM public.terminal t
    JOIN public.branch b ON b.id = t.branch_id
    JOIN public.company c ON c.id = b.company_id
    JOIN public.terminal_status s ON s.terminal_id = t.id AND s.deleted_at IS NULL
   WHERE t.id = p_terminal_id AND s.pull_cursor IS NOT NULL
     AND c.economic_group_id = (SELECT app.current_user_group())
     AND t.branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'))::uuid[])
$function$;

CREATE OR REPLACE FUNCTION app.transfer_nfes(p_transfers uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT COALESCE(pg_catalog.jsonb_object_agg(x.transfer_group, x.doc), '{}'::jsonb)
    FROM (
      SELECT DISTINCT ON (n.transfer_group) n.transfer_group, pg_catalog.jsonb_build_object(
               'id', n.id, 'series', n.series, 'number', n.number, 'access_key', n.access_key, 'status', n.status,
               'status_code', n.status_code, 'reason', n.reason, 'total_value', n.total_value,
               'authorized_at', n.authorized_at, 'can_issue', n.branch_id = ANY ((SELECT app.permitted_branch_ids('fiscal.nfe_issue'))::uuid[]),
               'canceled_at', n.canceled_at, 'cancel_reason', n.cancel_reason,
               'cancelable_until', CASE WHEN n.status = 'authorized' AND n.authorized_at > pg_catalog.now() - app.fiscal_cancel_window('55')
                                        THEN n.authorized_at + app.fiscal_cancel_window('55') END) AS doc
        FROM public.central_nfe n
       WHERE n.transfer_group = ANY (p_transfers) AND n.deleted_at IS NULL
         AND n.economic_group_id = (SELECT app.current_user_group()) AND n.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.view'))::uuid[])
       ORDER BY n.transfer_group, n.created_at DESC, n.id DESC
    ) x
$function$;

CREATE OR REPLACE FUNCTION app.payables(p_filters jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  f_branch uuid;
  f_supplier uuid;
  f_from date;
  f_to date;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'open');
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
    f_from := NULLIF(f ->> 'from', '')::date;
    f_to := NULLIF(f ->> 'to', '')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das contas a pagar.';
  END;
  IF f_status NOT IN ('open', 'overdue', 'paid', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das contas a pagar.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', v_today,
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', p.id, 'branch_id', p.branch_id, 'branch_name', b.name, 'invoice_id', p.invoice_id,
               'invoice_number', i.number, 'invoice_series', i.series, 'supplier_id', p.supplier_id,
               'supplier_name', COALESCE(s.trade_name, s.legal_name, i.emitter_name), 'line', p.line, 'number', p.number,
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount - p.paid_principal,
               'status', p.status, 'paid_at', p.paid_at, 'overdue', p.status <> 'paid' AND p.due_date < v_today,
               'can_pay', p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[]),
               'payments', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', x.id, 'paid_on', x.paid_on, 'principal', x.principal, 'interest', x.interest, 'discount', x.discount,
                          'paid_amount', x.paid_amount, 'method', x.method, 'note', x.note, 'paid_by_name', u.name,
                          'reversed_at', x.reversed_at, 'reversed_by_name', ru.name, 'reversal_reason', x.reversal_reason)
                          ORDER BY x.created_at, x.id)
                   FROM public.purchase_payable_payment x
                   JOIN public.user_account u ON u.id = x.paid_by
                   LEFT JOIN public.user_account ru ON ru.id = x.reversed_by
                  WHERE x.payable_id = p.id AND x.deleted_at IS NULL), '[]'::jsonb))
               ORDER BY p.due_date, p.id)
        FROM (SELECT * FROM public.purchase_payable p0
               WHERE p0.economic_group_id = (SELECT app.current_user_group()) AND p0.deleted_at IS NULL
                 AND p0.branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])
                 AND (p0.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR p0.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[]))
                 AND (f_branch IS NULL OR p0.branch_id = f_branch)
                 AND (f_supplier IS NULL OR p0.supplier_id = f_supplier)
                 AND (f_from IS NULL OR p0.due_date >= f_from) AND (f_to IS NULL OR p0.due_date <= f_to)
                 AND CASE f_status WHEN 'open' THEN p0.status <> 'paid'
                                   WHEN 'overdue' THEN p0.status <> 'paid' AND p0.due_date < v_today
                                   WHEN 'paid' THEN p0.status = 'paid'
                                   ELSE true END
               ORDER BY p0.due_date, p0.id LIMIT 500) p
        JOIN public.branch b ON b.id = p.branch_id
        JOIN public.purchase_invoice i ON i.id = p.invoice_id
        LEFT JOIN public.supplier s ON s.id = p.supplier_id), '[]'::jsonb));
END;
$function$;

CREATE OR REPLACE FUNCTION app.purchase_invoice_returns(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'can_return', i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.return'))::uuid[]) AND i.status = 'posted',
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_id', it.id, 'item_number', it.item_number, 'description', it.description,
               'unit', p.unit, 'fractional', u.fractional, 'invoice_unit', it.unit,
               'entered', b.entered, 'returned', b.returned, 'available', b.entered - b.returned,
               'batches', b.batches) ORDER BY it.item_number)
        FROM public.purchase_invoice_item it
        JOIN public.product p ON p.id = it.product_id
        LEFT JOIN LATERAL (SELECT mu.fractional FROM app.measure_units() mu WHERE mu.code = p.unit) u ON true
        JOIN LATERAL (
          SELECT pg_catalog.sum(x.entered) AS entered, pg_catalog.sum(x.returned) AS returned,
                 pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'batch_id', x.batch_id, 'batch_number', pb.batch_number, 'expires_on', pb.expires_on,
                   'entered', x.entered, 'returned', x.returned, 'available', x.entered - x.returned)
                   ORDER BY pb.expires_on NULLS FIRST, pb.batch_number) AS batches
            FROM app.purchase_item_return_balance(it.id) x
            LEFT JOIN public.product_batch pb ON pb.id = x.batch_id
        ) b ON b.entered IS NOT NULL
       WHERE it.invoice_id = i.id AND it.deleted_at IS NULL
    ), '[]'::jsonb),
    'returns', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', r.id, 'number', r.number, 'reason', r.reason, 'created_at', r.created_at, 'user_name', ua.name,
               'products_value', r.products_value, 'discount_value', r.discount_value, 'freight_value', r.freight_value,
               'insurance_value', r.insurance_value, 'other_value', r.other_value, 'ipi_value', r.ipi_value,
               'st_value', r.st_value, 'fcp_st_value', r.fcp_st_value, 'total_value', r.total_value,
               'items', (
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'item_number', it.item_number, 'description', it.description, 'quantity', ri.quantity,
                          'unit', p.unit, 'invoice_quantity', ri.invoice_quantity, 'invoice_unit', it.unit,
                          'batch_number', pb.batch_number, 'unit_price', ri.unit_price, 'total_value', ri.total_value)
                          ORDER BY it.item_number, pb.batch_number)
                   FROM public.purchase_return_item ri
                   JOIN public.purchase_invoice_item it ON it.id = ri.invoice_item_id
                   JOIN public.product p ON p.id = ri.product_id
                   LEFT JOIN public.product_batch pb ON pb.id = ri.batch_id
                  WHERE ri.return_id = r.id AND ri.deleted_at IS NULL
               )) ORDER BY r.number)
        FROM public.purchase_return r
        JOIN public.user_account ua ON ua.id = r.user_id
       WHERE r.invoice_id = i.id AND r.deleted_at IS NULL
    ), '[]'::jsonb)
  )
    FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.economic_group_id = (SELECT app.current_user_group()) AND i.deleted_at IS NULL
     AND i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
$function$;

CREATE OR REPLACE FUNCTION app.purchase_invoice_return_nfes(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', n.id, 'return_id', n.purchase_return_id, 'series', n.series, 'number', n.number, 'access_key', n.access_key,
           'status', n.status, 'protocol', n.protocol, 'status_code', n.status_code, 'reason', n.reason,
           'total_value', n.total_value, 'emitted_at', n.emitted_at, 'authorized_at', n.authorized_at,
           'canceled_at', n.canceled_at, 'cancel_reason', n.cancel_reason,
           'cancelable_until', CASE WHEN n.status = 'authorized' AND n.authorized_at > pg_catalog.now() - app.fiscal_cancel_window('55')
                                    THEN n.authorized_at + app.fiscal_cancel_window('55') END)
           ORDER BY n.created_at, n.id), '[]'::jsonb)
    FROM public.central_nfe n
    JOIN public.purchase_return r ON r.id = n.purchase_return_id
    JOIN public.purchase_invoice i ON i.id = r.invoice_id
   WHERE r.invoice_id = p_invoice_id AND n.deleted_at IS NULL AND i.economic_group_id = (SELECT app.current_user_group())
     AND i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
$function$;

CREATE OR REPLACE FUNCTION app.stock_count_items(p_count_id uuid)
 RETURNS TABLE(id uuid, product_id uuid, product_code bigint, product_name text, batch_number text, expires_on date, quantity numeric, source text, updated_at timestamp with time zone)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT i.id, i.product_id, p.code, p.display_name, i.batch_number, i.expires_on, i.quantity, i.source, i.updated_at
    FROM public.stock_count_item i
    JOIN public.stock_count c ON c.id = i.count_id
    JOIN public.product p ON p.id = i.product_id
   WHERE i.count_id = p_count_id AND i.deleted_at IS NULL AND c.deleted_at IS NULL
     AND c.economic_group_id = (SELECT app.current_user_group())
     AND (c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.opening'))::uuid[]) OR c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.view'))::uuid[]))
   ORDER BY p.display_name, p.code, i.batch_number NULLS FIRST
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
