-- Up Migration

-- Instalador do PDV para um computador novo: a versão mais nova liberada para todos (nunca a de teste),
-- para quem pode cadastrar terminal. NULL enquanto nenhuma foi liberada.
CREATE FUNCTION app.pdv_installer_file() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('terminals.request') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'pdv_installer_file sem terminals.request.';
  END IF;
  RETURN (
    SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version,
                                         'fileName', r.file_name, 'size', r.size_bytes)
      FROM public.app_release r
     WHERE r.app = 'pdv' AND r.platform = 'windows' AND r.status = 'general' AND r.deleted_at IS NULL
     ORDER BY app.version_rank(r.app_version) DESC
     LIMIT 1
  );
END;
$$;

REVOKE ALL ON FUNCTION app.pdv_installer_file() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_installer_file() TO farmaerp_app;
