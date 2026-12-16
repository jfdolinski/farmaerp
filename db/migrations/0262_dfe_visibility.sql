-- Download de notas: o motivo de cada espera fica à vista.
--  * ciência automática que não consegue falar com a Sefaz deixa o motivo no resumo (antes, só no log);
--  * a consulta do XML das notas com ciência guarda a última resposta da Sefaz;
--  * a busca pela chave tenta de novo mais cedo (2, 5, 10, 20, 30 e depois 60 minutos);
--  * a lista de resumos diz por que a rotina não deu a ciência de uma nota.

ALTER TABLE public.purchase_invoice_summary
  ADD COLUMN awareness_unreachable boolean NOT NULL DEFAULT false,
  ADD COLUMN last_query_message text,
  ADD CONSTRAINT purchase_invoice_summary_last_query_message_check CHECK (pg_catalog.length(last_query_message) <= 500);

COMMENT ON COLUMN public.purchase_invoice_summary.awareness_unreachable IS
  'A última tentativa da ciência automática não conseguiu falar com a Sefaz (não é recusa).';
COMMENT ON COLUMN public.purchase_invoice_summary.last_query_message IS
  'Última resposta da consulta do XML completo, enquanto a nota não chega.';

-- Espera até a próxima tentativa da busca pela chave: curta no começo, porque a Sefaz costuma
-- liberar o XML poucos minutos depois da ciência.
CREATE FUNCTION app.key_request_wait_minutes(p_attempts integer) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN COALESCE(p_attempts, 0) <= 1 THEN 2
              WHEN p_attempts = 2 THEN 5
              WHEN p_attempts = 3 THEN 10
              WHEN p_attempts = 4 THEN 20
              WHEN p_attempts = 5 THEN 30
              ELSE 60 END
$$;

CREATE OR REPLACE FUNCTION app.dfe_claim_key_requests(p_limit integer DEFAULT 10)
 RETURNS TABLE(request_id uuid, branch_id uuid, company_id uuid, cnpj text, state text, access_key text, needs_awareness boolean, encrypted_pfx bytea, encrypted_password bytea)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  candidate public.purchase_key_request;
  sync public.branch_dfe_sync;
  taken integer := 0;
BEGIN
  PERFORM app.require_dfe_worker();
  FOR candidate IN
    SELECT r.* FROM public.purchase_key_request r
     WHERE r.status = 'pending' AND r.deleted_at IS NULL
       AND (r.last_query_at IS NULL
            OR r.last_query_at < pg_catalog.now() - pg_catalog.make_interval(mins => app.key_request_wait_minutes(r.attempts)))
     ORDER BY r.last_query_at NULLS FIRST, r.id
     FOR UPDATE SKIP LOCKED
  LOOP
    EXIT WHEN taken >= LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50);
    IF candidate.attempts >= 12 THEN
      UPDATE public.purchase_key_request
         SET status = 'failed', finished_at = pg_catalog.clock_timestamp(),
             message = 'A Sefaz não liberou o XML depois de 12 tentativas. Confira a chave ou peça o XML ao fornecedor.'
       WHERE id = candidate.id;
      CONTINUE;
    END IF;
    SELECT * INTO sync FROM public.branch_dfe_sync s
     WHERE s.branch_id = candidate.branch_id AND s.deleted_at IS NULL
     FOR UPDATE;
    CONTINUE WHEN NOT FOUND;
    IF sync.query_window_start IS NULL OR sync.query_window_start < pg_catalog.now() - interval '1 hour' THEN
      UPDATE public.branch_dfe_sync SET query_window_start = pg_catalog.now(), query_count = 0 WHERE id = sync.id;
      sync.query_count := 0;
    END IF;
    CONTINUE WHEN sync.query_count >= 15;
    CONTINUE WHEN NOT EXISTS (
      SELECT 1 FROM public.branch_certificate bc
       WHERE bc.branch_id = candidate.branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
    );
    UPDATE public.branch_dfe_sync SET query_count = query_count + 1 WHERE id = sync.id;
    UPDATE public.purchase_key_request SET last_query_at = pg_catalog.now(), attempts = attempts + 1 WHERE id = candidate.id;
    taken := taken + 1;
    RETURN QUERY
      SELECT candidate.id, b.id, b.company_id, b.cnpj::text, b.state::text, candidate.access_key,
             candidate.awareness_at IS NULL, bc.encrypted_pfx, bc.encrypted_password
        FROM public.branch b
        JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
       WHERE b.id = candidate.branch_id;
  END LOOP;
END;
$function$;

-- Resposta da Sefaz à ciência automática: a recusa conta como tentativa (para depois de 3).
CREATE OR REPLACE FUNCTION app.dfe_awareness_result(p_summary_id uuid, p_registered boolean, p_protocol text, p_message text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  IF COALESCE(p_registered, false) THEN
    UPDATE public.purchase_invoice_summary
       SET awareness_at = pg_catalog.clock_timestamp(), awareness_auto = true,
           awareness_protocol = CASE WHEN p_protocol ~ '^[0-9]{15}$' THEN p_protocol END,
           awareness_message = NULL, awareness_unreachable = false, last_query_at = NULL
     WHERE id = p_summary_id AND deleted_at IS NULL AND awareness_at IS NULL;
  ELSE
    UPDATE public.purchase_invoice_summary
       SET awareness_attempts = awareness_attempts + 1, awareness_unreachable = false,
           awareness_message = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500)
     WHERE id = p_summary_id AND deleted_at IS NULL AND awareness_at IS NULL;
  END IF;
END;
$$;

-- A ciência automática não conseguiu falar com a Sefaz: o motivo fica no resumo e a rotina tenta
-- de novo na hora seguinte. Não conta como recusa, para uma queda da Sefaz não parar a rotina.
CREATE FUNCTION app.dfe_awareness_failure(p_summary_id uuid, p_message text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  UPDATE public.purchase_invoice_summary
     SET awareness_unreachable = true,
         awareness_message = COALESCE(pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500),
                                      'A comunicação com a Sefaz falhou.')
   WHERE id = p_summary_id AND deleted_at IS NULL AND awareness_at IS NULL;
END;
$$;

-- Última resposta da consulta do XML de uma nota que já teve a ciência e ainda não chegou.
CREATE FUNCTION app.dfe_summary_query_result(p_branch_id uuid, p_access_key text, p_message text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  UPDATE public.purchase_invoice_summary
     SET last_query_message = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500)
   WHERE branch_id = p_branch_id AND access_key = p_access_key AND deleted_at IS NULL AND invoice_id IS NULL;
END;
$$;

-- A lista diz por que a rotina não deu a ciência (awareness_blocker) e o que a Sefaz respondeu.
--   old: emitida há mais de 10 dias; attempts: a Sefaz recusou 3 vezes.
DROP FUNCTION app.list_purchase_summaries(uuid);
CREATE FUNCTION app.list_purchase_summaries(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS TABLE(id uuid, branch_id uuid, branch_name text, access_key text, emitter_document text, emitter_name text, issued_at timestamp with time zone, total numeric, situation smallint, awareness_at timestamp with time zone, awareness_by_name text, can_manage boolean, awareness_auto boolean, awareness_message text, awareness_unreachable boolean, awareness_blocker text, last_query_at timestamp with time zone, last_query_message text)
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
         s.last_query_at, s.last_query_message
    FROM public.purchase_invoice_summary s
    JOIN public.branch b ON b.id = s.branch_id
    LEFT JOIN public.branch_dfe_sync y ON y.branch_id = s.branch_id AND y.deleted_at IS NULL
    LEFT JOIN public.user_account u ON u.id = s.awareness_by
   WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
     AND s.operation_type = 1
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
     AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
   ORDER BY s.issued_at DESC, s.id DESC
   LIMIT 200
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.key_request_wait_minutes(integer), app.dfe_awareness_failure(uuid, text),
  app.dfe_summary_query_result(uuid, text, text), app.list_purchase_summaries(uuid)
  TO farmaerp_app;
