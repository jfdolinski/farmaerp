-- Up Migration

-- Refazer vínculos com o Catálogo (pedido de 21/12/2026), na Plataforma, cliente por cliente: tira o
-- vínculo de todos os produtos do cliente (inclusive os feitos à mão e os com cópia própria, que só
-- perdem o vínculo; a cópia fica guardada) e vincula de novo com a regra de hoje: código de barras
-- principal de 13 dígitos, não interno, um item só no Catálogo, ativo, não pendente, cliente com chave.
-- Dois produtos com o mesmo item: fica com o de menor código. O que não voltar fica sem Catálogo para
-- vincular à mão (ou pela rotina do dia, quando o Catálogo guardar o item).
-- O desvínculo de propósito feito antes deixa de segurar o vínculo automático: o evento "reset" do
-- produto vale como recomeço (o histórico continua lá, nada é apagado).

ALTER TABLE product_catalog_event DROP CONSTRAINT product_catalog_event_kind_check;
ALTER TABLE product_catalog_event ADD CONSTRAINT product_catalog_event_kind_check CHECK (kind IN (
  'search', 'lookup', 'linked', 'changed', 'unlinked', 'refreshed', 'blocked', 'unblocked', 'detached', 'cloned', 'reset'
));

-- Registro de cada vez que a plataforma refez os vínculos de um cliente.
CREATE TABLE catalog_relink_run (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  unlinked integer NOT NULL,
  relinked integer NOT NULL,
  without_catalog integer NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX catalog_relink_run_economic_group_id_idx ON catalog_relink_run (economic_group_id);
CREATE INDEX catalog_relink_run_user_id_idx ON catalog_relink_run (user_id);
CREATE INDEX catalog_relink_run_occurred_at_idx ON catalog_relink_run (occurred_at DESC);
CALL app.apply_table_standard('public.catalog_relink_run');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON catalog_relink_run
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'user_id', 'unlinked', 'relinked', 'without_catalog', 'occurred_at', 'deleted_at');
-- Só pela função da plataforma.
CREATE POLICY catalog_relink_run_select ON catalog_relink_run FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_catalog_relink_run WITH (security_invoker = true) AS SELECT * FROM catalog_relink_run WHERE deleted_at IS NULL;

-- Desvínculo de propósito que ainda vale: um "unlinked" sem um "reset" depois dele.
CREATE FUNCTION app.catalog_unlinked_on_purpose(p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.product_catalog_event e
     WHERE e.product_id = p_product_id AND e.kind = 'unlinked' AND e.deleted_at IS NULL
       AND NOT EXISTS (
         SELECT 1 FROM public.product_catalog_event r
          WHERE r.product_id = e.product_id AND r.kind = 'reset' AND r.deleted_at IS NULL AND r.occurred_at >= e.occurred_at))
$$;

-- 0307 com o recomeço: o desvínculo anterior ao "reset" não conta mais.
CREATE OR REPLACE FUNCTION app.catalog_link_allowed(p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT EXISTS (
           SELECT 1 FROM public.product p
             JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
             JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
             JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
            WHERE p.id = p_product_id)
     AND NOT app.catalog_unlinked_on_purpose(p_product_id)
$$;

-- 0283 com o recomeço (a rotina do dia também esquece o desvínculo anterior ao "reset").
CREATE OR REPLACE FUNCTION app.catalog_link_pending()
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
    JOIN LATERAL (
      SELECT pg_catalog.max(k.updated_at) AS changed_at FROM public.company c
        JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
        JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
       WHERE c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    ) keys ON keys.changed_at IS NOT NULL
   WHERE p.deleted_at IS NULL AND p.catalog_product_id IS NULL
     AND pb.code ~ '^[0-9]{13}$'
     -- Quem tirou o vínculo de propósito decide de novo à mão (até a plataforma refazer os vínculos).
     AND NOT EXISTS (
       SELECT 1 FROM public.product_catalog_event e
        WHERE e.product_id = p.id AND e.kind = 'unlinked' AND e.deleted_at IS NULL
          AND NOT EXISTS (
            SELECT 1 FROM public.product_catalog_event r
             WHERE r.product_id = p.id AND r.kind = 'reset' AND r.deleted_at IS NULL AND r.occurred_at >= e.occurred_at))
$function$;

-- 0308 com o recomeço: a tela do produto não diz mais "desvinculado de propósito" depois do "reset".
CREATE OR REPLACE FUNCTION app.catalog_link_reason(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  target public.product;
  barcode public.product_barcode;
  active uuid[];
  inactive public.catalog_product;
  other public.product;
BEGIN
  SELECT * INTO target FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF target.id IS NULL THEN
    RETURN NULL;
  END IF;
  IF target.catalog_product_id IS NOT NULL THEN
    RETURN jsonb_build_object('reason', 'linked');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.company c
      JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
      JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
     WHERE c.economic_group_id = target.economic_group_id AND c.deleted_at IS NULL) THEN
    RETURN jsonb_build_object('reason', 'no_key');
  END IF;
  IF app.catalog_unlinked_on_purpose(target.id) THEN
    RETURN jsonb_build_object('reason', 'unlinked');
  END IF;
  SELECT * INTO barcode FROM public.product_barcode pb
   WHERE pb.product_id = target.id AND pb.is_primary AND pb.deleted_at IS NULL
   LIMIT 1;
  IF barcode.id IS NULL THEN
    RETURN jsonb_build_object('reason', 'no_barcode');
  END IF;
  IF barcode.is_internal THEN
    RETURN jsonb_build_object('reason', 'internal', 'code', barcode.code);
  END IF;
  IF barcode.code !~ '^[0-9]{13}$' THEN
    RETURN jsonb_build_object('reason', 'not_ean13', 'code', barcode.code);
  END IF;
  -- Os mesmos itens que app.catalog_link_target considera (ativos), e depois os que não servem.
  SELECT pg_catalog.array_agg(DISTINCT cp.id) INTO active
    FROM public.catalog_product_barcode cb
    JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
     AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
     AND NOT cp.external_pending AND cp.external_removed_at IS NULL
   WHERE app.normalize_barcode(cb.code) = barcode.code AND cb.deleted_at IS NULL;
  IF active IS NULL THEN
    SELECT cp.* INTO inactive
      FROM public.catalog_product_barcode cb
      JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
       AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
     WHERE app.normalize_barcode(cb.code) = barcode.code AND cb.deleted_at IS NULL
     ORDER BY cp.external_pending DESC
     LIMIT 1;
    IF inactive.id IS NULL THEN
      RETURN jsonb_build_object('reason', 'not_stored', 'code', barcode.code);
    END IF;
    RETURN jsonb_build_object('reason', CASE WHEN inactive.external_pending THEN 'pending' ELSE 'removed' END,
                              'code', barcode.code, 'itemId', inactive.id);
  END IF;
  IF pg_catalog.cardinality(active) > 1 THEN
    RETURN jsonb_build_object('reason', 'several', 'code', barcode.code);
  END IF;
  SELECT * INTO other FROM public.product p
   WHERE p.economic_group_id = target.economic_group_id AND p.catalog_product_id = active[1] AND p.deleted_at IS NULL
   ORDER BY p.code
   LIMIT 1;
  IF other.id IS NOT NULL THEN
    RETURN jsonb_build_object('reason', 'used', 'code', barcode.code, 'itemId', active[1],
                              'productId', other.id, 'productCode', other.code, 'productName', other.display_name);
  END IF;
  RETURN jsonb_build_object('reason', 'ready', 'code', barcode.code, 'itemId', active[1]);
END;
$$;

-- Clientes que a plataforma pode escolher (com quantos produtos vinculados cada um tem hoje).
CREATE FUNCTION app.catalog_relink_groups()
RETURNS TABLE (group_id uuid, name text, products integer, linked integer)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN QUERY
    SELECT g.id, g.name,
           (SELECT pg_catalog.count(*)::integer FROM public.product p WHERE p.economic_group_id = g.id AND p.deleted_at IS NULL),
           (SELECT pg_catalog.count(*)::integer FROM public.product p
             WHERE p.economic_group_id = g.id AND p.deleted_at IS NULL AND p.catalog_product_id IS NOT NULL)
      FROM public.economic_group g
     WHERE g.deleted_at IS NULL
     ORDER BY g.name, g.id;
END;
$$;

/*
 * Refaz os vínculos de um cliente, tudo numa transação: desvincula todos os produtos, registra o
 * "reset" em cada produto (e em quem tinha desvínculo de propósito) e vincula de novo pela regra de
 * hoje com os itens guardados aqui. Devolve quantos perderam o vínculo, quantos voltaram e quantos
 * ficaram sem Catálogo. Só o administrador da plataforma.
 */
CREATE FUNCTION app.catalog_relink(p_group_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_unlinked integer;
  v_relinked integer := 0;
  v_without integer;
  v_has_key boolean;
BEGIN
  PERFORM app.require_platform_admin();
  IF p_group_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.economic_group g WHERE g.id = p_group_id AND g.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('economic_group %s.', p_group_id);
  END IF;
  -- Um cliente de cada vez: duas pessoas refazendo o mesmo cliente esperam uma pela outra.
  PERFORM 1 FROM public.economic_group g WHERE g.id = p_group_id FOR UPDATE;

  -- Recomeço no histórico de cada produto vinculado ou com desvínculo de propósito.
  INSERT INTO public.product_catalog_event (
    economic_group_id, product_id, kind, source, previous_catalog_product_id, user_id
  )
  SELECT p.economic_group_id, p.id, 'reset', 'manual', p.catalog_product_id, v_user
    FROM public.product p
   WHERE p.economic_group_id = p_group_id AND p.deleted_at IS NULL
     AND (p.catalog_product_id IS NOT NULL OR EXISTS (
       SELECT 1 FROM public.product_catalog_event e
        WHERE e.product_id = p.id AND e.kind = 'unlinked' AND e.deleted_at IS NULL));

  -- Sem o registro genérico de "vínculo desfeito": o "reset" acima já conta a história.
  PERFORM pg_catalog.set_config('app.catalog_copy', 'on', true);
  UPDATE public.product p SET catalog_product_id = NULL
   WHERE p.economic_group_id = p_group_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NOT NULL;
  GET DIAGNOSTICS v_unlinked = ROW_COUNT;
  PERFORM pg_catalog.set_config('app.catalog_copy', '', true);

  -- Regra de hoje (0283/0307), de uma vez: cliente com chave, principal de 13 dígitos não interno,
  -- um item só, ativo e não pendente; o item vai para o produto de menor código.
  SELECT EXISTS (
    SELECT 1 FROM public.company c
      JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
      JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
     WHERE c.economic_group_id = p_group_id AND c.deleted_at IS NULL) INTO v_has_key;
  IF v_has_key THEN
    PERFORM pg_catalog.set_config('app.catalog_source', 'barcode', true);
    WITH candidate AS (
      SELECT p.id AS product_id, p.code, pg_catalog.min(cp.id::text)::uuid AS item_id
        FROM public.product p
        JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND NOT pb.is_internal AND pb.deleted_at IS NULL
        JOIN public.catalog_product_barcode cb ON app.normalize_barcode(cb.code) = pb.code AND cb.deleted_at IS NULL
        JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
         AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
         AND NOT cp.external_pending AND cp.external_removed_at IS NULL
       WHERE p.economic_group_id = p_group_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL
         AND pb.code ~ '^[0-9]{13}$'
       GROUP BY p.id, p.code
      HAVING pg_catalog.count(DISTINCT cp.id) = 1
    ), ranked AS (
      SELECT c.product_id, c.item_id,
             pg_catalog.row_number() OVER (PARTITION BY c.item_id ORDER BY c.code, c.product_id) AS position
        FROM candidate c
    )
    UPDATE public.product p SET catalog_product_id = r.item_id
      FROM ranked r
     WHERE p.id = r.product_id AND r.position = 1 AND p.catalog_product_id IS NULL;
    GET DIAGNOSTICS v_relinked = ROW_COUNT;
    PERFORM pg_catalog.set_config('app.catalog_source', '', true);
  END IF;

  SELECT pg_catalog.count(*)::integer INTO v_without
    FROM public.product p
   WHERE p.economic_group_id = p_group_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL;

  INSERT INTO public.catalog_relink_run (economic_group_id, user_id, unlinked, relinked, without_catalog)
  VALUES (p_group_id, v_user, v_unlinked, v_relinked, v_without);

  RETURN pg_catalog.jsonb_build_object(
    'groupId', p_group_id,
    'name', (SELECT g.name FROM public.economic_group g WHERE g.id = p_group_id),
    'unlinked', v_unlinked, 'relinked', v_relinked, 'withoutCatalog', v_without, 'hasKey', v_has_key);
END;
$$;

-- Últimas vezes que a plataforma refez os vínculos.
CREATE FUNCTION app.catalog_relink_runs(p_limit integer DEFAULT 20)
RETURNS TABLE (id uuid, group_name text, user_name text, unlinked integer, relinked integer, without_catalog integer, occurred_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN QUERY
    SELECT r.id, g.name, u.name, r.unlinked, r.relinked, r.without_catalog, r.occurred_at
      FROM public.catalog_relink_run r
      JOIN public.economic_group g ON g.id = r.economic_group_id
      LEFT JOIN public.user_account u ON u.id = r.user_id
     WHERE r.deleted_at IS NULL
     ORDER BY r.occurred_at DESC, r.id DESC
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100);
END;
$$;

REVOKE ALL ON FUNCTION app.catalog_unlinked_on_purpose(uuid), app.catalog_relink_groups(), app.catalog_relink(uuid),
  app.catalog_relink_runs(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_relink_groups(), app.catalog_relink(uuid), app.catalog_relink_runs(integer) TO farmaerp_app;
GRANT SELECT ON catalog_relink_run, v_catalog_relink_run TO farmaerp_app;
