-- Up Migration

-- Suri Impressão (app Windows que compartilha as impressoras com os PDVs) no mesmo serviço de
-- versões: o CI envia o instalador assinado e o administrador da plataforma libera. O app instalado
-- confere a versão liberada sem login (o instalador não tem segredo nem dado de cliente) e só
-- instala o arquivo cuja assinatura confere com a chave do Suri, por isso a assinatura vai junto.
ALTER TABLE app_release DROP CONSTRAINT app_release_app_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_app_check CHECK (app IN ('pdv', 'customer_display', 'staff', 'print_server'));
ALTER TABLE app_release DROP CONSTRAINT app_release_platform_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_platform_check CHECK (
  (app = 'pdv' AND platform IN ('windows', 'linux'))
  OR (app IN ('customer_display', 'staff') AND platform = 'android')
  OR (app = 'print_server' AND platform = 'windows')
);

-- Instalador do Suri Impressão: a versão mais nova liberada. Sem nenhuma, null.
CREATE FUNCTION app.public_print_server_file() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version, 'fileName', r.file_name,
                                       'size', r.size_bytes, 'sha256', r.sha256, 'signature', r.signature)
    FROM public.app_release r
   WHERE r.app = 'print_server' AND r.status = 'general' AND r.deleted_at IS NULL
   ORDER BY app.version_rank(r.app_version) DESC
   LIMIT 1
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.public_print_server_file() TO farmaerp_app;
