-- Up Migration

-- PDV para Android no mesmo serviço de versões do Windows: o CI envia o APK com o número da versão do
-- dia, o administrador da plataforma libera e o PDV instalado baixa e pede a instalação ao Android.
ALTER TABLE app_release DROP CONSTRAINT app_release_platform_check;
ALTER TABLE app_release ADD CONSTRAINT app_release_platform_check CHECK (
  (app = 'pdv' AND platform IN ('windows', 'linux', 'android'))
  OR (app IN ('customer_display', 'staff') AND platform = 'android')
  OR (app = 'print_server' AND platform = 'windows')
);

-- APK para um aparelho novo (QR Code de Terminais): a versão mais nova liberada. Sem nenhuma, null.
CREATE FUNCTION app.public_pdv_android_file() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version, 'fileName', r.file_name,
                                       'size', r.size_bytes, 'sha256', r.sha256)
    FROM public.app_release r
   WHERE r.app = 'pdv' AND r.platform = 'android' AND r.status = 'general' AND r.deleted_at IS NULL
   ORDER BY app.version_rank(r.app_version) DESC
   LIMIT 1
$$;

-- Windows e Android saem com o mesmo número: conta só os terminais do sistema da versão (terminal
-- sem o sistema conhecido conta como Windows, o único que existia).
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
           WHERE s.app_version = r.app_version AND s.deleted_at IS NULL
             AND COALESCE((SELECT q.platform FROM public.terminal_pairing_request q
                            WHERE q.terminal_id = t.id AND q.deleted_at IS NULL
                            ORDER BY q.created_at DESC LIMIT 1), 'windows') = r.platform),
         (SELECT pg_catalog.count(DISTINCT e.terminal_id)::integer FROM public.terminal_update_event e
           WHERE e.release_id = r.id AND e.status = 'applied'),
         (SELECT pg_catalog.count(DISTINCT e.terminal_id)::integer FROM public.terminal_update_event e
           WHERE e.release_id = r.id AND e.status = 'rolled_back')
    FROM public.app_release r
   WHERE r.deleted_at IS NULL
   ORDER BY r.app, r.platform, app.version_rank(r.app_version) DESC;
END;
$$;

REVOKE ALL ON FUNCTION app.public_pdv_android_file() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.public_pdv_android_file() TO farmaerp_app;
