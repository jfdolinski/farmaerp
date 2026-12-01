-- Up Migration

-- Catálogo direto (C3-1): o FarmaERP deixa de guardar a cópia inteira do Catálogo.
-- * A busca do cadastro vai direto à API do Catálogo; os itens achados ficam guardados para poder
--   vincular, e o que não for vinculado sai na limpeza do dia seguinte.
-- * Uma vez ao dia, a lista do Catálogo (uma chamada, com ETag) atualiza só os itens guardados.
-- * A limpeza tira (exclusão lógica) os itens sem produto vinculado há mais de um dia, com os códigos.

ALTER TABLE catalog_sync_run
  ADD COLUMN pruned integer CONSTRAINT catalog_sync_run_pruned_check CHECK (pruned >= 0);

CREATE OR REPLACE FUNCTION app.catalog_sync_start(p_trigger text, p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  run_id uuid;
BEGIN
  PERFORM app.require_catalog_worker();
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('catalog_sync'));
  -- Cópia que ficou pela metade (a API caiu no meio) vira falha.
  UPDATE public.catalog_sync_run SET status = 'failed', finished_at = pg_catalog.now(), message = 'Interrompida.'
   WHERE status = 'running' AND started_at < pg_catalog.now() - interval '30 minutes';
  IF EXISTS (SELECT 1 FROM public.catalog_sync_run WHERE status = 'running') THEN
    RETURN NULL;
  END IF;
  -- Uma vez ao dia: a rotina confere de hora em hora, mas só busca a lista 23 horas depois da última.
  IF p_trigger = 'schedule' AND EXISTS (
    SELECT 1 FROM public.catalog_sync_run r
     WHERE r.status IN ('updated', 'unchanged') AND r.started_at > pg_catalog.now() - interval '23 hours'
  ) THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'A ligação com o Catálogo não está configurada.' USING ERRCODE = 'FA228', DETAIL = 'Filial sem chave do Catálogo.';
  END IF;
  INSERT INTO public.catalog_sync_run (trigger, branch_id) VALUES (p_trigger, p_branch_id) RETURNING id INTO run_id;
  RETURN pg_catalog.jsonb_build_object(
    'runId', run_id,
    'etag', (SELECT r.etag FROM public.catalog_sync_run r WHERE r.status IN ('updated', 'unchanged') AND r.etag IS NOT NULL
              ORDER BY r.started_at DESC LIMIT 1),
    -- Impressão digital dos itens guardados (os vinculados e os achados na busca do dia): só esses
    -- são atualizados; o resto da lista é descartado.
    'hashes', COALESCE((
      SELECT pg_catalog.jsonb_object_agg(cp.source_key, cp.external_hash) FROM public.catalog_product cp
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
    ), '{}'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_sync_finish(p_run_id uuid, p_result jsonb, p_seen text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  gone integer := 0;
  dropped integer := 0;
  run public.catalog_sync_run;
BEGIN
  PERFORM app.require_catalog_worker();
  IF p_seen IS NOT NULL AND (p_result ->> 'status') = 'updated' THEN
    UPDATE public.catalog_product cp SET external_removed_at = pg_catalog.now()
     WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
       AND cp.source_key <> ALL (p_seen);
    GET DIAGNOSTICS gone = ROW_COUNT;
  END IF;
  IF (p_result ->> 'status') IN ('updated', 'unchanged') THEN
    WITH unused AS (
      UPDATE public.catalog_product cp SET deleted_at = pg_catalog.clock_timestamp()
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL
         AND cp.updated_at < pg_catalog.now() - interval '1 day'
         AND NOT EXISTS (SELECT 1 FROM public.product p WHERE p.catalog_product_id = cp.id AND p.deleted_at IS NULL)
      RETURNING cp.id
    ), codes AS (
      UPDATE public.catalog_product_barcode cb SET deleted_at = pg_catalog.clock_timestamp()
        FROM unused WHERE cb.catalog_product_id = unused.id AND cb.deleted_at IS NULL
      RETURNING cb.id
    )
    SELECT pg_catalog.count(*) INTO dropped FROM unused;
  END IF;
  UPDATE public.catalog_sync_run r
     SET status = p_result ->> 'status', finished_at = pg_catalog.now(), etag = pg_catalog.left(p_result ->> 'etag', 200),
         items = (p_result ->> 'items')::integer, changed = (p_result ->> 'changed')::integer,
         failed = (p_result ->> 'failed')::integer, removed = gone, pruned = dropped, message = pg_catalog.left(p_result ->> 'message', 500)
   WHERE r.id = p_run_id AND r.status = 'running'
  RETURNING * INTO run;
  IF run.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'catalog_sync_run.';
  END IF;
  RETURN pg_catalog.jsonb_build_object('removed', gone, 'pruned', dropped);
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_sync_status() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN pg_catalog.jsonb_build_object(
    'items', (SELECT pg_catalog.count(*) FROM public.catalog_product cp
               WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL),
    'pending', (SELECT pg_catalog.count(*) FROM public.catalog_product cp
                 WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL AND cp.external_pending),
    'removed', (SELECT pg_catalog.count(*) FROM public.catalog_product cp
                 WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NOT NULL),
    'imagesDue', (SELECT pg_catalog.count(*) FROM public.catalog_product cp
                   WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
                     AND cp.external_image_urls IS NOT NULL AND cp.external_images_done IS DISTINCT FROM cp.external_image_urls
                     AND EXISTS (SELECT 1 FROM public.product p WHERE p.catalog_product_id = cp.id AND p.deleted_at IS NULL)),
    'branches', (SELECT pg_catalog.count(*) FROM public.branch b WHERE b.deleted_at IS NULL),
    'branchesWithKey', (SELECT pg_catalog.count(*) FROM public.branch_catalog_key k
                         JOIN public.branch b ON b.id = k.branch_id AND b.deleted_at IS NULL WHERE k.deleted_at IS NULL),
    -- Até 20 filiais sem chave, com o cliente, para a Plataforma avisar.
    'withoutKey', COALESCE((
      SELECT pg_catalog.jsonb_agg(x.label ORDER BY x.label) FROM (
        SELECT g.name || ' · ' || b.name AS label FROM public.branch b
          JOIN public.company c ON c.id = b.company_id JOIN public.economic_group g ON g.id = c.economic_group_id
         WHERE b.deleted_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = b.id AND k.deleted_at IS NULL)
         ORDER BY 1 LIMIT 20) x
    ), '[]'::jsonb),
    'runs', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', r.id, 'trigger', r.trigger, 'status', r.status, 'branch', r.branch_label, 'startedAt', r.started_at, 'finishedAt', r.finished_at,
               'items', r.items, 'changed', r.changed, 'failed', r.failed, 'removed', r.removed, 'pruned', r.pruned, 'message', r.message)
               ORDER BY r.started_at DESC)
        FROM (SELECT run.*, g.name || ' · ' || b.name AS branch_label FROM public.catalog_sync_run run
                JOIN public.branch b ON b.id = run.branch_id JOIN public.company c ON c.id = b.company_id
                JOIN public.economic_group g ON g.id = c.economic_group_id
               ORDER BY run.started_at DESC LIMIT 10) r
    ), '[]'::jsonb)
  );
END;
$$;

-- Itens achados na busca direta, na ordem em que o Catálogo devolveu (mesmo formato da busca).
CREATE FUNCTION app.catalog_items(p_source_keys text[])
RETURNS TABLE (
  id uuid, name text, active_ingredient text, manufacturer text, ms_registration text,
  controlled_class text, ncm text, cest text, barcodes text[], product_id uuid, pending boolean,
  brand text, department text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT cp.id, cp.name, cp.active_ingredient, m.name, cp.ms_registration, cp.controlled_class,
         cp.ncm, cp.cest,
         ARRAY(
           SELECT cb.code FROM public.catalog_product_barcode cb
            WHERE cb.catalog_product_id = cp.id AND cb.deleted_at IS NULL
            ORDER BY cb.code
         ),
         (SELECT p.id FROM public.product p
           WHERE p.catalog_product_id = cp.id AND p.deleted_at IS NULL
             AND p.economic_group_id = app.current_user_group()),
         cp.external_pending, cp.brand, cp.department
    FROM pg_catalog.unnest(p_source_keys[1:50]) WITH ORDINALITY AS k(source_key, n)
    JOIN public.catalog_product cp ON cp.source_key = k.source_key AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
   ORDER BY k.n
$$;
REVOKE ALL ON FUNCTION app.catalog_items(text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_items(text[]) TO farmaerp_app;
