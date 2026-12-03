-- Up Migration

-- O app da tela do cliente se atualiza sozinho: além do arquivo, precisa do tamanho e da impressão
-- digital (SHA-256) da versão liberada, para conferir o que baixou.
CREATE OR REPLACE FUNCTION app.public_customer_display_file() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('app', r.app, 'platform', r.platform, 'version', r.app_version, 'fileName', r.file_name,
                                       'size', r.size_bytes, 'sha256', r.sha256)
    FROM public.app_release r
   WHERE r.app = 'customer_display' AND r.status = 'general' AND r.deleted_at IS NULL
   ORDER BY app.version_rank(r.app_version) DESC
   LIMIT 1
$$;
