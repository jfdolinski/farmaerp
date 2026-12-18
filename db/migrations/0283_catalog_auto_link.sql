-- Up Migration

-- Vínculo automático com o Catálogo (pedido de 18/12/2026): a atualização do Catálogo ("Atualizar
-- agora" da Plataforma e a do dia) passa a vincular sozinha os produtos sem Catálogo de todos os
-- clientes, pelo código de barras principal do produto (os outros códigos não contam). Ficam de
-- fora: cliente sem chave do Catálogo em nenhuma filial, produto que alguém já desvinculou, código
-- interno da loja, item pendente ou fora do Catálogo e item já usado por outro produto do cliente.

ALTER TABLE public.catalog_sync_run
  ADD COLUMN linked integer CONSTRAINT catalog_sync_run_linked_check CHECK (linked >= 0);

-- Produtos que esperam o vínculo automático, com o código de barras principal. "fresh" marca o que
-- ainda não foi procurado em nenhuma lista: produto, código ou chave do cliente que mudou depois da
-- última rodada boa que já vinculava.
CREATE FUNCTION app.catalog_link_pending()
RETURNS TABLE (product_id uuid, economic_group_id uuid, code text, fresh boolean)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
  WITH last_run AS (
    SELECT pg_catalog.max(r.started_at) AS at FROM public.catalog_sync_run r
     WHERE r.status IN ('updated', 'unchanged') AND r.linked IS NOT NULL
  )
  SELECT p.id, p.economic_group_id, pb.code,
         last_run.at IS NULL OR p.updated_at > last_run.at OR pb.updated_at > last_run.at OR keys.changed_at > last_run.at
    FROM public.product p
    JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND NOT pb.is_internal AND pb.deleted_at IS NULL
   CROSS JOIN last_run
    -- A chave é o que dá direito ao Catálogo: cliente sem chave em nenhuma filial fica de fora.
    JOIN LATERAL (
      SELECT pg_catalog.max(k.updated_at) AS changed_at FROM public.company c
        JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
        JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
       WHERE c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    ) keys ON keys.changed_at IS NOT NULL
   WHERE p.deleted_at IS NULL AND p.catalog_product_id IS NULL
     AND pb.code ~ '^[0-9]{13}$'
     -- Quem tirou o vínculo de propósito decide de novo à mão.
     AND NOT EXISTS (
       SELECT 1 FROM public.product_catalog_event e
        WHERE e.product_id = p.id AND e.kind = 'unlinked' AND e.deleted_at IS NULL)
$function$;

-- Códigos que a rotina procura na lista do Catálogo (sem repetir). Com algum "fresh", a rotina pede
-- a lista inteira mesmo que ela não tenha mudado lá.
CREATE FUNCTION app.catalog_link_codes()
RETURNS TABLE (code text, fresh boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $function$
BEGIN
  PERFORM app.require_catalog_worker();
  RETURN QUERY SELECT pending.code, pg_catalog.bool_or(pending.fresh) FROM app.catalog_link_pending() pending GROUP BY pending.code;
END;
$function$;

-- Vincula cada produto pendente ao item guardado que tem o código de barras principal dele. O
-- vínculo que a tabela recusar (item pendente, por exemplo) fica para a mão. Devolve quantos vinculou
-- e grava na rodada.
CREATE FUNCTION app.catalog_auto_link(p_run_id uuid)
RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $function$
DECLARE
  pending record;
  total integer := 0;
BEGIN
  PERFORM app.require_catalog_worker();
  PERFORM pg_catalog.set_config('app.catalog_source', 'barcode', true);
  FOR pending IN
    SELECT w.product_id, pg_catalog.min(cp.id::text)::uuid AS item_id
      FROM app.catalog_link_pending() w
      JOIN public.catalog_product_barcode cb ON app.normalize_barcode(cb.code) = w.code AND cb.deleted_at IS NULL
      JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
       AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
       AND NOT cp.external_pending AND cp.external_removed_at IS NULL
     WHERE NOT EXISTS (
             SELECT 1 FROM public.product other
              WHERE other.economic_group_id = w.economic_group_id AND other.catalog_product_id = cp.id AND other.deleted_at IS NULL)
     GROUP BY w.product_id
    -- O mesmo código em mais de um item (8 e 13 dígitos do mesmo número): não é certo, fica para a mão.
    HAVING pg_catalog.count(DISTINCT cp.id) = 1
     ORDER BY w.product_id
  LOOP
    BEGIN
      UPDATE public.product SET catalog_product_id = pending.item_id
       WHERE id = pending.product_id AND catalog_product_id IS NULL AND deleted_at IS NULL;
      IF FOUND THEN
        total := total + 1;
      END IF;
    EXCEPTION WHEN OTHERS THEN
      -- Dois produtos do cliente disputando o mesmo item, item recusado: segue para o próximo.
      NULL;
    END;
  END LOOP;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
  UPDATE public.catalog_sync_run r SET linked = total WHERE r.id = p_run_id AND r.status = 'running';
  RETURN total;
END;
$function$;

REVOKE ALL ON FUNCTION app.catalog_link_pending(), app.catalog_link_codes(), app.catalog_auto_link(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_link_codes(), app.catalog_auto_link(uuid) TO farmaerp_app;

-- A situação da Plataforma mostra quantos produtos cada rodada vinculou.
CREATE OR REPLACE FUNCTION app.catalog_sync_status()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
               'items', r.items, 'changed', r.changed, 'failed', r.failed, 'removed', r.removed, 'pruned', r.pruned, 'linked', r.linked, 'message', r.message)
               ORDER BY r.started_at DESC)
        FROM (SELECT run.*, g.name || ' · ' || b.name AS branch_label FROM public.catalog_sync_run run
                JOIN public.branch b ON b.id = run.branch_id JOIN public.company c ON c.id = b.company_id
                JOIN public.economic_group g ON g.id = c.economic_group_id
               ORDER BY run.started_at DESC LIMIT 10) r
    ), '[]'::jsonb)
  );
END;
$function$;
