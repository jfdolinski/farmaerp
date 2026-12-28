-- Up Migration

-- Aguardando ciência: tirar da lista a nota que não interessa (por exemplo, a que a Sefaz não aceita mais
-- porque passou do prazo da ciência). Só limpa a tela: nada vai à Sefaz, o resumo continua guardado e dá
-- para trazer de volta. Se o XML completo chegar, a nota segue para a entrada do mesmo jeito.

ALTER TABLE public.purchase_invoice_summary
  ADD COLUMN dismissed boolean NOT NULL DEFAULT false,
  ADD COLUMN dismissed_at timestamptz,
  ADD COLUMN dismissed_by uuid REFERENCES public.user_account (id),
  ADD COLUMN dismiss_reason text
    CONSTRAINT purchase_invoice_summary_dismiss_reason_check
    CHECK (pg_catalog.btrim(dismiss_reason) <> '' AND pg_catalog.length(dismiss_reason) <= 500),
  ADD COLUMN restored_at timestamptz,
  ADD COLUMN restored_by uuid REFERENCES public.user_account (id),
  ADD CONSTRAINT purchase_invoice_summary_dismissed_check
    CHECK (NOT dismissed OR (dismissed_at IS NOT NULL AND dismissed_by IS NOT NULL AND dismiss_reason IS NOT NULL));

COMMENT ON COLUMN public.purchase_invoice_summary.dismissed IS
  'Fora da lista Aguardando ciência. Quem tirou, quando e por quê ficam mesmo depois de a nota voltar.';

-- Tira da lista (com motivo) ou traz de volta os resumos informados; devolve quantos mudaram. O que já
-- estava assim, ou já chegou completo, é ignorado.
CREATE FUNCTION app.set_purchase_summaries_dismissed(p_summary_ids uuid[], p_dismissed boolean, p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_reason text := CASE WHEN p_dismissed THEN app.require_reason(p_reason) END;
  v_wanted integer;
  v_found integer;
  v_branch uuid;
  v_changed integer;
BEGIN
  SELECT pg_catalog.count(DISTINCT x) INTO v_wanted FROM pg_catalog.unnest(p_summary_ids) x;
  PERFORM 1 FROM public.purchase_invoice_summary s
   WHERE s.id = ANY (p_summary_ids) AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
   ORDER BY s.id FOR UPDATE;
  GET DIAGNOSTICS v_found = ROW_COUNT;
  IF v_wanted = 0 OR v_found <> v_wanted THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s de %s resumos encontrados.', v_found, v_wanted);
  END IF;
  FOR v_branch IN SELECT DISTINCT s.branch_id FROM public.purchase_invoice_summary s WHERE s.id = ANY (p_summary_ids) LOOP
    PERFORM app.require_invoice_branch(v_branch);
  END LOOP;
  IF p_dismissed THEN
    UPDATE public.purchase_invoice_summary
       SET dismissed = true, dismissed_at = pg_catalog.clock_timestamp(), dismissed_by = app.current_user_id(),
           dismiss_reason = v_reason, restored_at = NULL, restored_by = NULL
     WHERE id = ANY (p_summary_ids) AND NOT dismissed AND invoice_id IS NULL;
  ELSE
    UPDATE public.purchase_invoice_summary
       SET dismissed = false, restored_at = pg_catalog.clock_timestamp(), restored_by = app.current_user_id()
     WHERE id = ANY (p_summary_ids) AND dismissed;
  END IF;
  GET DIAGNOSTICS v_changed = ROW_COUNT;
  RETURN v_changed;
END;
$$;

-- A lista traz também as que saíram, no fim, com quem tirou e o motivo.
DROP FUNCTION app.list_purchase_summaries(uuid);
CREATE FUNCTION app.list_purchase_summaries(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, access_key text, emitter_document text, emitter_name text, issued_at timestamp with time zone, total numeric, situation smallint, awareness_at timestamp with time zone, awareness_by_name text, can_manage boolean, awareness_auto boolean, awareness_message text, awareness_unreachable boolean, awareness_blocker text, last_query_at timestamp with time zone, last_query_message text, dismissed boolean, dismissed_at timestamp with time zone, dismissed_by_name text, dismiss_reason text)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT s.id, s.branch_id, b.name, s.access_key, s.emitter_document, s.emitter_name, s.issued_at, s.total, s.situation,
         s.awareness_at, u.name, s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]),
         s.awareness_auto, s.awareness_message, s.awareness_unreachable,
         CASE WHEN s.awareness_at IS NOT NULL OR s.situation <> 1 OR NOT COALESCE(y.enabled AND y.auto_awareness, false) THEN NULL
              WHEN s.issued_at <= pg_catalog.now() - interval '10 days' THEN 'old'
              WHEN s.awareness_attempts >= 3 THEN 'attempts'
         END,
         s.last_query_at, s.last_query_message, s.dismissed, s.dismissed_at, du.name, s.dismiss_reason
    FROM public.purchase_invoice_summary s
    JOIN public.branch b ON b.id = s.branch_id
    LEFT JOIN public.branch_dfe_sync y ON y.branch_id = s.branch_id AND y.deleted_at IS NULL
    LEFT JOIN public.user_account u ON u.id = s.awareness_by
    LEFT JOIN public.user_account du ON du.id = s.dismissed_by
   WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
     AND s.operation_type = 1
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
     AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
   ORDER BY s.dismissed, s.issued_at DESC, s.id DESC
   LIMIT 200
$function$;

-- A ciência automática não vale para a nota tirada da lista: nada vai à Sefaz por ela.
CREATE OR REPLACE FUNCTION app.dfe_claim_awareness(p_environment smallint, p_limit integer DEFAULT 10)
RETURNS TABLE (
  summary_id uuid, branch_id uuid, company_id uuid, cnpj text, access_key text,
  encrypted_pfx bytea, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  RETURN QUERY
  WITH due AS (
    SELECT s.id
      FROM public.purchase_invoice_summary s
      JOIN public.branch_dfe_sync y ON y.branch_id = s.branch_id AND y.deleted_at IS NULL AND y.enabled AND y.auto_awareness
           AND y.nsu_environment = p_environment
      JOIN public.branch_certificate bc ON bc.branch_id = s.branch_id AND bc.deleted_at IS NULL
           AND bc.valid_to > pg_catalog.now()
     WHERE s.deleted_at IS NULL AND s.awareness_at IS NULL AND s.invoice_id IS NULL AND s.situation = 1
       AND s.operation_type = 1 AND NOT s.dismissed
       AND s.issued_at > pg_catalog.now() - interval '10 days'
       AND s.awareness_attempts < 3
       AND (s.awareness_attempt_at IS NULL OR s.awareness_attempt_at < pg_catalog.now() - interval '1 hour')
     ORDER BY s.awareness_attempt_at NULLS FIRST, s.issued_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50)
     FOR UPDATE OF s SKIP LOCKED
  ), claimed AS (
    UPDATE public.purchase_invoice_summary s SET awareness_attempt_at = pg_catalog.now()
      FROM due WHERE s.id = due.id
    RETURNING s.id, s.branch_id, s.access_key
  )
  SELECT c.id, c.branch_id, b.company_id, b.cnpj::text, c.access_key, bc.encrypted_pfx, bc.encrypted_password
    FROM claimed c
    JOIN public.branch b ON b.id = c.branch_id
    JOIN public.branch_certificate bc ON bc.branch_id = c.branch_id AND bc.deleted_at IS NULL;
END;
$$;

-- Os contadores deixam de fora as que saíram da lista.
CREATE OR REPLACE FUNCTION app.dfe_sync_status()
RETURNS TABLE (
  branch_id uuid, branch_name text, enabled boolean, has_certificate boolean, certificate_valid_to timestamptz,
  last_run_at timestamptz, next_run_at timestamptz, last_status text, last_message text, last_error text,
  waiting_awareness bigint, can_manage boolean,
  nfse_last_run_at timestamptz, nfse_next_run_at timestamptz, nfse_last_status text, nfse_last_message text,
  nfse_last_error text, auto_awareness boolean, sefaz_environment smallint, last_nsu text, max_nsu text,
  auto_confirmation boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(s.enabled, false), bc.id IS NOT NULL AND bc.valid_to > pg_catalog.now(), bc.valid_to,
         s.last_run_at, s.next_run_at, s.last_status, s.last_message, s.last_error,
         (SELECT pg_catalog.count(*) FROM public.purchase_invoice_summary ps
           WHERE ps.branch_id = b.id AND ps.deleted_at IS NULL AND ps.invoice_id IS NULL AND ps.awareness_at IS NULL
             AND ps.situation = 1 AND NOT ps.dismissed),
         app.has_permission('fiscal.certificate', b.id),
         s.nfse_last_run_at, s.nfse_next_run_at, s.nfse_last_status, s.nfse_last_message, s.nfse_last_error,
         COALESCE(s.auto_awareness, false), s.nsu_environment, s.last_nsu, s.max_nsu,
         COALESCE(s.auto_confirmation, false)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = app.current_user_group()
    LEFT JOIN public.branch_dfe_sync s ON s.branch_id = b.id AND s.deleted_at IS NULL
    LEFT JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY b.name
$$;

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
           (SELECT k.status FROM public.purchase_checkin k WHERE k.invoice_id = i.id AND k.deleted_at IS NULL) AS checkin_status,
           (SELECT pg_catalog.jsonb_build_object('received_at', g.received_at, 'received_by_name', ru.name, 'volumes', g.volumes,
                                                 'invoice_volumes', app.goods_receipt_invoice_volumes(g.id),
                                                 'branch_id', g.branch_id, 'branch_name', gb.name)
              FROM public.goods_receipt_invoice gi
              JOIN public.goods_receipt g ON g.id = gi.receipt_id
              JOIN public.branch gb ON gb.id = g.branch_id
              JOIN public.user_account ru ON ru.id = g.received_by
             WHERE gi.economic_group_id = i.economic_group_id AND gi.access_key = i.access_key AND gi.deleted_at IS NULL) AS receipt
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
       AND s.operation_type = 1 AND s.situation = 1 AND NOT s.dismissed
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
               'receipt', f.receipt, 'volumes', app.purchase_invoice_volumes(f.content),
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_purchase_summaries_dismissed(uuid[], boolean, text), app.list_purchase_summaries(uuid)
  TO farmaerp_app;
