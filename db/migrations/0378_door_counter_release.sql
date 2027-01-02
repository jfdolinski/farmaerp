-- Up Migration

-- Suri Contador (celular Android que conta quem entra e quem sai da loja) no mesmo serviço de versões
-- dos outros apps: o CI envia o APK assinado e o administrador da plataforma libera. O celular baixa
-- sem login, pelo QR Code de Terminais: o APK não tem segredo nem dado de cliente.
ALTER TABLE app_release DROP CONSTRAINT app_release_app_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_app_check
  CHECK (app IN ('pdv', 'customer_display', 'staff', 'print_server', 'door_counter'));
ALTER TABLE app_release DROP CONSTRAINT app_release_platform_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_platform_check CHECK (
  (app = 'pdv' AND platform IN ('windows', 'linux', 'android'))
  OR (app IN ('customer_display', 'staff', 'door_counter') AND platform = 'android')
  OR (app = 'print_server' AND platform = 'windows')
);

-- Arquivo do Suri Contador: a versão mais nova liberada. Sem nenhuma, null.
CREATE FUNCTION app.public_door_counter_file() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version, 'fileName', r.file_name,
                                       'size', r.size_bytes, 'sha256', r.sha256)
    FROM public.app_release r
   WHERE r.app = 'door_counter' AND r.status = 'general' AND r.deleted_at IS NULL
   ORDER BY app.version_rank(r.app_version) DESC
   LIMIT 1
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.public_door_counter_file() TO farmaerp_app;
