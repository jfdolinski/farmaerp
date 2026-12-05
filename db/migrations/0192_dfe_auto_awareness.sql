-- Up Migration
-- Download das notas de compra: ciência automática por filial e ambiente da Sefaz usado na busca.
--
-- 1. Ciência automática: a filial que liga a opção deixa a rotina dar a ciência da operação em cada
--    resumo novo, e o XML completo chega sem clique. Fica desligada por padrão, porque a ciência é
--    uma manifestação oficial em nome da empresa.
-- 2. Ambiente da busca: a homologação pode buscar na Sefaz de produção (notas de verdade). O NSU de
--    um ambiente não vale no outro, então a filial guarda de qual ambiente é o NSU e recomeça do
--    zero quando o ambiente muda.

ALTER TABLE branch_dfe_sync
  ADD COLUMN auto_awareness boolean NOT NULL DEFAULT false,
  ADD COLUMN nsu_environment smallint CONSTRAINT branch_dfe_sync_nsu_environment_check CHECK (nsu_environment IN (1, 2));

ALTER TABLE purchase_invoice_summary
  ADD COLUMN awareness_auto boolean NOT NULL DEFAULT false,
  ADD COLUMN awareness_attempts smallint NOT NULL DEFAULT 0
    CONSTRAINT purchase_invoice_summary_awareness_attempts_check CHECK (awareness_attempts >= 0),
  ADD COLUMN awareness_attempt_at timestamptz,
  ADD COLUMN awareness_message text
    CONSTRAINT purchase_invoice_summary_awareness_message_check CHECK (length(awareness_message) <= 500);

-- A ciência dada pela rotina não tem usuário; a dada na tela continua com o nome de quem deu.
ALTER TABLE purchase_invoice_summary DROP CONSTRAINT purchase_invoice_summary_awareness_check;
ALTER TABLE purchase_invoice_summary ADD CONSTRAINT purchase_invoice_summary_awareness_check CHECK (
  CASE WHEN awareness_at IS NULL THEN awareness_by IS NULL AND NOT awareness_auto
       ELSE (awareness_by IS NULL) = awareness_auto END
);

CREATE INDEX purchase_invoice_summary_auto_awareness_idx ON purchase_invoice_summary (branch_id, issued_at)
  WHERE awareness_at IS NULL AND invoice_id IS NULL AND situation = 1 AND deleted_at IS NULL;

-- Liga ou desliga a ciência automática da filial. Quem cuida do certificado decide.
CREATE FUNCTION app.set_dfe_auto_awareness(p_branch_id uuid, p_enabled boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('fiscal.certificate', p_branch_id);
BEGIN
  INSERT INTO public.branch_dfe_sync (economic_group_id, branch_id, enabled, auto_awareness)
  SELECT c.economic_group_id, target.id, false, COALESCE(p_enabled, false)
    FROM public.company c WHERE c.id = target.company_id
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL
  DO UPDATE SET auto_awareness = EXCLUDED.auto_awareness;
  -- Ligou agora: as notas que já tinham sido recusadas ganham nova chance.
  IF COALESCE(p_enabled, false) THEN
    UPDATE public.purchase_invoice_summary
       SET awareness_attempts = 0, awareness_attempt_at = NULL, awareness_message = NULL
     WHERE branch_id = target.id AND deleted_at IS NULL AND awareness_at IS NULL AND awareness_attempts > 0;
  END IF;
END;
$$;

-- A rodada informa o ambiente da Sefaz em que vai buscar. Mudou o ambiente, o NSU recomeça.
DROP FUNCTION app.dfe_claim_branches(integer);
CREATE FUNCTION app.dfe_claim_branches(p_limit integer DEFAULT 10, p_environment smallint DEFAULT NULL)
RETURNS TABLE (
  branch_id uuid, company_id uuid, cnpj text, state text, last_nsu text,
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
      FROM public.branch_dfe_sync s
      JOIN public.branch b ON b.id = s.branch_id AND b.deleted_at IS NULL
      JOIN public.branch_certificate bc ON bc.branch_id = s.branch_id AND bc.deleted_at IS NULL
           AND bc.valid_to > pg_catalog.now()
     WHERE s.enabled AND s.deleted_at IS NULL AND s.next_run_at <= pg_catalog.now()
       AND (s.locked_until IS NULL OR s.locked_until < pg_catalog.now())
     ORDER BY s.next_run_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50)
     FOR UPDATE OF s SKIP LOCKED
  ), claimed AS (
    UPDATE public.branch_dfe_sync s
       SET locked_until = pg_catalog.now() + interval '10 minutes',
           last_nsu = CASE WHEN p_environment IS NOT NULL AND s.nsu_environment IS NOT NULL AND s.nsu_environment <> p_environment
                           THEN '000000000000000' ELSE s.last_nsu END,
           max_nsu = CASE WHEN p_environment IS NOT NULL AND s.nsu_environment IS NOT NULL AND s.nsu_environment <> p_environment
                          THEN NULL ELSE s.max_nsu END,
           nsu_environment = COALESCE(p_environment, s.nsu_environment)
      FROM due WHERE s.id = due.id
    RETURNING s.branch_id, s.last_nsu
  )
  SELECT c.branch_id, b.company_id, b.cnpj::text, b.state::text, c.last_nsu, bc.encrypted_pfx, bc.encrypted_password
    FROM claimed c
    JOIN public.branch b ON b.id = c.branch_id
    JOIN public.branch_certificate bc ON bc.branch_id = c.branch_id AND bc.deleted_at IS NULL;
END;
$$;

-- Resumos que a rotina pode dar ciência agora: filial com a opção ligada e certificado válido, nota
-- autorizada, emitida há no máximo 10 dias (prazo da ciência na Sefaz), ainda sem XML. Uma recusa
-- da Sefaz conta como tentativa; depois de 3, a nota fica para a ciência na tela.
CREATE FUNCTION app.dfe_claim_awareness(p_environment smallint, p_limit integer DEFAULT 10)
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
       AND s.operation_type = 1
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

-- Resposta da Sefaz à ciência automática. Registrada: o resumo entra na fila do XML completo.
-- Recusada: conta a tentativa e guarda o motivo para a tela.
CREATE FUNCTION app.dfe_awareness_result(p_summary_id uuid, p_registered boolean, p_protocol text, p_message text)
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
           awareness_message = NULL, last_query_at = NULL
     WHERE id = p_summary_id AND deleted_at IS NULL AND awareness_at IS NULL;
  ELSE
    UPDATE public.purchase_invoice_summary
       SET awareness_attempts = awareness_attempts + 1,
           awareness_message = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500)
     WHERE id = p_summary_id AND deleted_at IS NULL AND awareness_at IS NULL;
  END IF;
END;
$$;

-- A ciência dada na tela limpa a recusa anterior da rotina.
CREATE OR REPLACE FUNCTION app.record_awareness(p_summary_id uuid, p_protocol text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  summary public.purchase_invoice_summary;
BEGIN
  SELECT * INTO summary FROM public.purchase_invoice_summary s
   WHERE s.id = p_summary_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice_summary %s.', p_summary_id);
  END IF;
  PERFORM app.require_invoice_branch(summary.branch_id);
  UPDATE public.purchase_invoice_summary
     SET awareness_at = pg_catalog.clock_timestamp(), awareness_by = app.current_user_id(),
         awareness_protocol = NULLIF(p_protocol, ''), last_query_at = NULL, awareness_message = NULL
   WHERE id = summary.id AND awareness_at IS NULL;
END;
$$;

-- Situação por filial: também a ciência automática e o ambiente da Sefaz da última busca.
DROP FUNCTION app.dfe_sync_status();
CREATE FUNCTION app.dfe_sync_status()
RETURNS TABLE (
  branch_id uuid, branch_name text, enabled boolean, has_certificate boolean, certificate_valid_to timestamptz,
  last_run_at timestamptz, next_run_at timestamptz, last_status text, last_message text, last_error text,
  waiting_awareness bigint, can_manage boolean,
  nfse_last_run_at timestamptz, nfse_next_run_at timestamptz, nfse_last_status text, nfse_last_message text,
  nfse_last_error text, auto_awareness boolean, sefaz_environment smallint
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(s.enabled, false), bc.id IS NOT NULL AND bc.valid_to > pg_catalog.now(), bc.valid_to,
         s.last_run_at, s.next_run_at, s.last_status, s.last_message, s.last_error,
         (SELECT pg_catalog.count(*) FROM public.purchase_invoice_summary ps
           WHERE ps.branch_id = b.id AND ps.deleted_at IS NULL AND ps.invoice_id IS NULL AND ps.awareness_at IS NULL
             AND ps.situation = 1),
         app.has_permission('fiscal.certificate', b.id),
         s.nfse_last_run_at, s.nfse_next_run_at, s.nfse_last_status, s.nfse_last_message, s.nfse_last_error,
         COALESCE(s.auto_awareness, false), s.nsu_environment
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = app.current_user_group()
    LEFT JOIN public.branch_dfe_sync s ON s.branch_id = b.id AND s.deleted_at IS NULL
    LEFT JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY b.name
$$;

-- Lista da ciência: quem deu (pessoa ou rotina) e o motivo da recusa da ciência automática.
DROP FUNCTION app.list_purchase_summaries(uuid);
CREATE FUNCTION app.list_purchase_summaries(p_branch_id uuid DEFAULT NULL)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, access_key text, emitter_document text, emitter_name text,
  issued_at timestamptz, total numeric, situation smallint, awareness_at timestamptz, awareness_by_name text,
  can_manage boolean, awareness_auto boolean, awareness_message text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT s.id, s.branch_id, b.name, s.access_key, s.emitter_document, s.emitter_name, s.issued_at, s.total, s.situation,
         s.awareness_at, u.name, s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]),
         s.awareness_auto, s.awareness_message
    FROM public.purchase_invoice_summary s
    JOIN public.branch b ON b.id = s.branch_id
    LEFT JOIN public.user_account u ON u.id = s.awareness_by
   WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
     AND s.operation_type = 1
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
     AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
   ORDER BY s.issued_at DESC, s.id DESC
   LIMIT 200
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_dfe_auto_awareness(uuid, boolean), app.dfe_claim_branches(integer, smallint),
  app.dfe_claim_awareness(smallint, integer), app.dfe_awareness_result(uuid, boolean, text, text),
  app.record_awareness(uuid, text), app.dfe_sync_status(), app.list_purchase_summaries(uuid)
  TO farmaerp_app;
