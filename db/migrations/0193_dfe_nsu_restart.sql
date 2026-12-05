-- Up Migration
-- Download das notas: recomeço do NSU e posição da busca na tela.
--
-- A 0192 passou a guardar de qual ambiente da Sefaz é o NSU da filial, mas as filiais que já tinham
-- buscado antes dela ficaram sem essa marca: o NSU antigo (da homologação da Sefaz) foi mantido na
-- primeira busca em outro ambiente, e a Sefaz respondeu "nenhum documento". Como ainda não existe
-- produção publicada, todas as filiais recomeçam do zero uma vez, já na próxima rodada.
UPDATE branch_dfe_sync
   SET last_nsu = '000000000000000', max_nsu = NULL, next_run_at = now(), locked_until = NULL
 WHERE deleted_at IS NULL;

-- Situação por filial: também a posição da busca (último NSU lido e o maior que a Sefaz tem).
DROP FUNCTION app.dfe_sync_status();
CREATE FUNCTION app.dfe_sync_status()
RETURNS TABLE (
  branch_id uuid, branch_name text, enabled boolean, has_certificate boolean, certificate_valid_to timestamptz,
  last_run_at timestamptz, next_run_at timestamptz, last_status text, last_message text, last_error text,
  waiting_awareness bigint, can_manage boolean,
  nfse_last_run_at timestamptz, nfse_next_run_at timestamptz, nfse_last_status text, nfse_last_message text,
  nfse_last_error text, auto_awareness boolean, sefaz_environment smallint, last_nsu text, max_nsu text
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
         COALESCE(s.auto_awareness, false), s.nsu_environment, s.last_nsu, s.max_nsu
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = app.current_user_group()
    LEFT JOIN public.branch_dfe_sync s ON s.branch_id = b.id AND s.deleted_at IS NULL
    LEFT JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY b.name
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dfe_sync_status() TO farmaerp_app;
