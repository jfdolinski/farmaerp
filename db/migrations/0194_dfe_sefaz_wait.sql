-- Up Migration
-- Download das notas: respeito à espera de uma hora da Sefaz.
--
-- A Sefaz rejeita com 656 (consumo indevido) a consulta feita menos de uma hora depois de responder
-- que não há mais documentos. Desligar e ligar o download punha a filial na fila na hora, e isso
-- furava a espera. Agora ligar só adianta a busca quando a última tentativa nem teve resposta da
-- Sefaz (falha de conexão) ou quando a filial nunca buscou.
CREATE OR REPLACE FUNCTION app.set_dfe_sync(p_branch_id uuid, p_enabled boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('fiscal.certificate', p_branch_id);
BEGIN
  INSERT INTO public.branch_dfe_sync (economic_group_id, branch_id, enabled)
  SELECT c.economic_group_id, target.id, COALESCE(p_enabled, false)
    FROM public.company c WHERE c.id = target.company_id
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL
  DO UPDATE SET enabled = EXCLUDED.enabled,
                next_run_at = CASE WHEN EXCLUDED.enabled AND NOT public.branch_dfe_sync.enabled
                                        AND public.branch_dfe_sync.last_status IS NULL
                                   THEN LEAST(public.branch_dfe_sync.next_run_at, pg_catalog.now())
                                   ELSE public.branch_dfe_sync.next_run_at END,
                nfse_next_run_at = CASE WHEN EXCLUDED.enabled AND NOT public.branch_dfe_sync.enabled
                                        THEN LEAST(public.branch_dfe_sync.nfse_next_run_at, pg_catalog.now())
                                        ELSE public.branch_dfe_sync.nfse_next_run_at END;
END;
$$;

-- Fim da rodada. A posição (NSU) só anda para a frente, e só a resposta com ou sem documentos
-- (138 e 137) muda o maior NSU: uma rejeição, como a 656, vem com os NSU zerados.
CREATE OR REPLACE FUNCTION app.dfe_finish_branch(p_branch_id uuid, p_result jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  wait_minutes integer := LEAST(GREATEST(COALESCE((p_result ->> 'waitMinutes')::integer, 60), 1), 1440);
  new_status text := NULLIF(p_result ->> 'status', '');
  answered boolean := new_status IS NULL OR new_status IN ('137', '138');
BEGIN
  PERFORM app.require_dfe_worker();
  UPDATE public.branch_dfe_sync
     SET last_nsu = CASE WHEN answered THEN GREATEST(COALESCE(NULLIF(p_result ->> 'ultNsu', ''), last_nsu), last_nsu) ELSE last_nsu END,
         max_nsu = CASE WHEN new_status IN ('137', '138') THEN COALESCE(NULLIF(p_result ->> 'maxNsu', ''), max_nsu) ELSE max_nsu END,
         last_status = new_status,
         last_message = pg_catalog.left(NULLIF(p_result ->> 'message', ''), 500),
         last_error = NULLIF(p_result ->> 'error', ''),
         last_run_at = pg_catalog.clock_timestamp(),
         next_run_at = pg_catalog.clock_timestamp() + pg_catalog.make_interval(mins => wait_minutes),
         locked_until = NULL
   WHERE branch_id = p_branch_id AND deleted_at IS NULL;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_dfe_sync(uuid, boolean), app.dfe_finish_branch(uuid, jsonb) TO farmaerp_app;
