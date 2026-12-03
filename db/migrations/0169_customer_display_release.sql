-- Up Migration

-- App da tela do cliente (tablet Android) no mesmo serviço de versões do PDV: o CI envia o APK
-- assinado e o administrador da plataforma libera. O tablet baixa sem login, pelo QR Code do PDV:
-- o APK não tem segredo nem dado de cliente, e sozinho não se liga a caixa nenhum.
ALTER TABLE app_release DROP CONSTRAINT app_release_app_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_app_check CHECK (app IN ('pdv', 'customer_display'));
ALTER TABLE app_release DROP CONSTRAINT app_release_platform_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_platform_check CHECK (
  (app = 'pdv' AND platform IN ('windows', 'linux')) OR (app = 'customer_display' AND platform = 'android')
);

-- Arquivo do app da tela do cliente: a versão mais nova liberada. Sem nenhuma, null.
CREATE FUNCTION app.public_customer_display_file() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version, 'fileName', r.file_name)
    FROM public.app_release r
   WHERE r.app = 'customer_display' AND r.status = 'general' AND r.deleted_at IS NULL
   ORDER BY app.version_rank(r.app_version) DESC
   LIMIT 1
$$;

-- Terminais na versão: só faz sentido para o PDV (o app do tablet tem numeração própria).
CREATE OR REPLACE FUNCTION app.list_releases()
RETURNS TABLE (
  id uuid, app text, platform text, app_version text, size_bytes bigint, sha256 text, notes text, status text,
  created_at timestamptz, released_at timestamptz, withdrawn_at timestamptz,
  terminals_on integer, applied integer, rolled_back integer
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN QUERY
  SELECT r.id, r.app, r.platform, r.app_version, r.size_bytes, r.sha256, r.notes, r.status,
         r.created_at, r.released_at, r.withdrawn_at,
         (SELECT pg_catalog.count(*)::integer FROM public.terminal_status s
            JOIN public.terminal t ON t.id = s.terminal_id AND t.deleted_at IS NULL AND t.status = 'active'
           WHERE r.app = 'pdv' AND s.app_version = r.app_version AND s.deleted_at IS NULL),
         (SELECT pg_catalog.count(DISTINCT e.terminal_id)::integer FROM public.terminal_update_event e
           WHERE e.release_id = r.id AND e.status = 'applied'),
         (SELECT pg_catalog.count(DISTINCT e.terminal_id)::integer FROM public.terminal_update_event e
           WHERE e.release_id = r.id AND e.status = 'rolled_back')
    FROM public.app_release r
   WHERE r.deleted_at IS NULL
   ORDER BY r.app, r.platform, app.version_rank(r.app_version) DESC;
END;
$$;

REVOKE ALL ON FUNCTION app.public_customer_display_file() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.public_customer_display_file() TO farmaerp_app;
