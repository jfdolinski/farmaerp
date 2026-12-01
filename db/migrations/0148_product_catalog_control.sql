-- Up Migration

-- Controle do Catálogo por produto (C3-2).
-- O item do Catálogo é o mesmo para todos os clientes; para um produto parar de seguir o Catálogo sem
-- mexer nos outros, ele passa a usar uma cópia própria do item (dados, tributação, imagens e PMC):
-- * Bloquear atualização: cópia que lembra o item de origem; só muda quando alguém pede "Atualizar
--   pelo Catálogo" no produto; "Voltar a seguir o Catálogo" religa ao item.
-- * Desvincular: cópia sem origem; os dados e a tributação ficam como próprios do produto.
-- * Atualizar pelo Catálogo: no produto (vinculado ou bloqueado) e em lote (todos os vinculados).
-- Tudo fica na auditoria do Catálogo do produto. A cópia não aparece na busca e não é atualizada nem
-- limpa pela rotina do dia (só os itens "catalogo:").

ALTER TABLE catalog_product
  ADD COLUMN copy_kind text CONSTRAINT catalog_product_copy_kind_check CHECK (copy_kind IN ('blocked', 'detached')),
  ADD COLUMN copy_of text CONSTRAINT catalog_product_copy_of_check CHECK (copy_of ~ '^catalogo:[0-9]{1,12}$'),
  ADD COLUMN copy_product_id uuid REFERENCES product (id),
  ADD CONSTRAINT catalog_product_copy_shape_check CHECK (
    (copy_kind IS NULL) = (copy_product_id IS NULL) AND (copy_of IS NULL OR copy_kind = 'blocked')
    AND (copy_kind IS DISTINCT FROM 'blocked' OR copy_of IS NOT NULL)
  );
CREATE INDEX catalog_product_copy_product_id_idx ON catalog_product (copy_product_id);
-- A tela do produto lê a situação pela visão.
CREATE OR REPLACE VIEW v_catalog_product WITH (security_invoker = true) AS
  SELECT * FROM catalog_product WHERE deleted_at IS NULL;

ALTER TABLE product_catalog_event DROP CONSTRAINT product_catalog_event_kind_check;
ALTER TABLE product_catalog_event ADD CONSTRAINT product_catalog_event_kind_check CHECK (kind IN (
  'search', 'lookup', 'linked', 'changed', 'unlinked', 'refreshed', 'blocked', 'unblocked', 'detached'
));

-- Cópia própria do item para o produto: dados, tributação (todas as vigências), imagens e PMC.
CREATE FUNCTION app.catalog_copy_item(p_item_id uuid, p_product_id uuid, p_kind text, p_copy_of text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  src public.catalog_product;
  new_id uuid;
BEGIN
  SELECT * INTO src FROM public.catalog_product cp WHERE cp.id = p_item_id AND cp.deleted_at IS NULL;
  INSERT INTO public.catalog_product (
    source_key, name, active_ingredient, manufacturer_id, ms_registration, controlled_class, ncm, cest, search_text,
    external_hash, external_image_urls, external_images_done, tax_origin, brand, department, copy_kind, copy_of, copy_product_id
  ) VALUES (
    'copy:' || pg_catalog.gen_random_uuid()::text, src.name, src.active_ingredient, src.manufacturer_id, src.ms_registration,
    src.controlled_class, src.ncm, src.cest, src.search_text, src.external_hash, src.external_image_urls,
    src.external_images_done, src.tax_origin, src.brand, src.department, p_kind, p_copy_of, p_product_id
  ) RETURNING id INTO new_id;
  PERFORM app.catalog_copy_details(p_item_id, new_id);
  RETURN new_id;
END;
$$;

-- Tributação, imagens e PMC de um item para outro (a cópia).
CREATE FUNCTION app.catalog_copy_details(p_from uuid, p_to uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.catalog_product_tax (
    catalog_product_id, tax_regime, state, valid_from, cfop, origin, benefit_code, icms_cst, icms_csosn, icms_rate,
    icms_base_reduction, fcp_rate, st_base_mode, st_mva, st_rate, st_base_reduction, st_fcp_rate, pis_cst, pis_rate,
    cofins_cst, cofins_rate, ibs_cbs_cst, class_trib, ibs_state_rate, ibs_city_rate, cbs_rate, ibs_cbs_reduction,
    ibs_state_reduction, ibs_city_reduction, cbs_reduction
  )
  SELECT p_to, t.tax_regime, t.state, t.valid_from, t.cfop, t.origin, t.benefit_code, t.icms_cst, t.icms_csosn, t.icms_rate,
         t.icms_base_reduction, t.fcp_rate, t.st_base_mode, t.st_mva, t.st_rate, t.st_base_reduction, t.st_fcp_rate, t.pis_cst,
         t.pis_rate, t.cofins_cst, t.cofins_rate, t.ibs_cbs_cst, t.class_trib, t.ibs_state_rate, t.ibs_city_rate, t.cbs_rate,
         t.ibs_cbs_reduction, t.ibs_state_reduction, t.ibs_city_reduction, t.cbs_reduction
    FROM public.catalog_product_tax t
   WHERE t.catalog_product_id = p_from AND t.deleted_at IS NULL;
  INSERT INTO public.catalog_product_image (catalog_product_id, sort_order, is_main, sha256, width, height, full_webp, thumb_webp)
  SELECT p_to, i.sort_order, i.is_main, i.sha256, i.width, i.height, i.full_webp, i.thumb_webp
    FROM public.catalog_product_image i
   WHERE i.catalog_product_id = p_from AND i.deleted_at IS NULL;
  INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value)
  SELECT p_to, m.state, m.pmc_region, m.value
    FROM public.catalog_product_pmc m
   WHERE m.catalog_product_id = p_from AND m.deleted_at IS NULL;
END;
$$;

-- Produto do grupo de quem pede, com o item que ele usa hoje.
CREATE FUNCTION app.product_catalog_target(p_product_id uuid) RETURNS public.product
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  target public.product;
BEGIN
  SELECT * INTO target FROM public.product p
   WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL
   FOR UPDATE;
  IF target.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  RETURN target;
END;
$$;

CREATE FUNCTION app.product_catalog_event(p_product public.product, p_kind text, p_item uuid, p_previous uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.product_catalog_event (economic_group_id, product_id, kind, source, catalog_product_id, previous_catalog_product_id, user_id)
  VALUES (p_product.economic_group_id, p_product.id, p_kind, 'manual', p_item, p_previous, app.current_user_id())
$$;

-- Troca o item do produto sem o registro genérico de vínculo (a ação registra o próprio evento).
CREATE FUNCTION app.product_catalog_switch(p_product_id uuid, p_item uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM pg_catalog.set_config('app.catalog_copy', 'on', true);
  UPDATE public.product SET catalog_product_id = p_item WHERE id = p_product_id;
  PERFORM pg_catalog.set_config('app.catalog_copy', '', true);
END;
$$;

-- Bloquear atualização: o produto passa a usar a cópia do item de hoje.
CREATE FUNCTION app.product_catalog_block(p_product_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.product_catalog_target(p_product_id);
  item public.catalog_product;
  copy_id uuid;
BEGIN
  SELECT * INTO item FROM public.catalog_product cp WHERE cp.id = target.catalog_product_id AND cp.deleted_at IS NULL;
  IF item.id IS NULL OR item.copy_kind IS NOT NULL OR item.source_key NOT LIKE 'catalogo:%' THEN
    RAISE EXCEPTION 'Este produto não segue o Catálogo.' USING ERRCODE = 'FA232', DETAIL = 'Bloquear sem vínculo ao Catálogo.';
  END IF;
  copy_id := app.catalog_copy_item(item.id, target.id, 'blocked', item.source_key);
  PERFORM app.product_catalog_switch(target.id, copy_id);
  PERFORM app.product_catalog_event(target, 'blocked', copy_id, item.id);
END;
$$;

-- Desvincular: vinculado ou bloqueado, o produto fica com a cópia como própria (sem origem).
CREATE FUNCTION app.product_catalog_detach(p_product_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.product_catalog_target(p_product_id);
  item public.catalog_product;
  copy_id uuid;
BEGIN
  SELECT * INTO item FROM public.catalog_product cp WHERE cp.id = target.catalog_product_id AND cp.deleted_at IS NULL;
  IF item.id IS NULL OR item.copy_kind = 'detached' OR (item.copy_kind IS NULL AND item.source_key NOT LIKE 'catalogo:%') THEN
    RAISE EXCEPTION 'Este produto não segue o Catálogo.' USING ERRCODE = 'FA232', DETAIL = 'Desvincular sem vínculo ao Catálogo.';
  END IF;
  IF item.copy_kind = 'blocked' THEN
    UPDATE public.catalog_product SET copy_kind = 'detached', copy_of = NULL WHERE id = item.id;
    PERFORM app.product_catalog_event(target, 'detached', item.id, item.id);
  ELSE
    copy_id := app.catalog_copy_item(item.id, target.id, 'detached', NULL);
    PERFORM app.product_catalog_switch(target.id, copy_id);
    PERFORM app.product_catalog_event(target, 'detached', copy_id, item.id);
  END IF;
END;
$$;

/*
 * Situação do produto com o Catálogo, para a tela e para a API saber o que buscar: linked (segue),
 * blocked (cópia que só muda a pedido), detached (cópia própria), own (item que não é do Catálogo
 * externo) ou none. external_id é o número do item lá (vinculado ou bloqueado).
 */
CREATE FUNCTION app.product_catalog_state(p_product_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'mode', CASE WHEN cp.id IS NULL THEN 'none'
                 WHEN cp.copy_kind IS NOT NULL THEN cp.copy_kind
                 WHEN cp.source_key LIKE 'catalogo:%' THEN 'linked'
                 ELSE 'own' END,
    'item_id', cp.id,
    'external_id', pg_catalog.substr(COALESCE(cp.copy_of, CASE WHEN cp.source_key LIKE 'catalogo:%' THEN cp.source_key END), 10))
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage'))
$$;

/*
 * Atualizar pelo Catálogo, depois de a API gravar o item que veio de lá (p_item_id, o item
 * "catalogo:"). Vinculado: a tributação do item é buscada de novo. Bloqueado: a cópia recebe os
 * dados de agora (a tributação dela a API grava em seguida, estado por estado). Devolve o item cuja
 * tributação a API deve buscar e os estados com a chave de uma filial de cada.
 */
CREATE FUNCTION app.product_catalog_refreshed(p_product_id uuid, p_item_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.product_catalog_target(p_product_id);
  current_item public.catalog_product;
  fresh public.catalog_product;
BEGIN
  SELECT * INTO current_item FROM public.catalog_product cp WHERE cp.id = target.catalog_product_id AND cp.deleted_at IS NULL;
  SELECT * INTO fresh FROM public.catalog_product cp WHERE cp.id = p_item_id AND cp.deleted_at IS NULL;
  IF current_item.id IS NULL OR fresh.id IS NULL OR fresh.source_key NOT LIKE 'catalogo:%'
     -- O item tem de ser o vinculado ou a origem da cópia bloqueada (a desvinculada não tem origem e
     -- o nome "copy:" dela nunca é de um item do Catálogo).
     OR fresh.source_key IS DISTINCT FROM COALESCE(current_item.copy_of, current_item.source_key) THEN
    RAISE EXCEPTION 'Este produto não segue o Catálogo.' USING ERRCODE = 'FA232', DETAIL = 'Atualizar com outro item ou sem vínculo.';
  END IF;
  IF current_item.copy_kind = 'blocked' THEN
    UPDATE public.catalog_product cp
       SET name = fresh.name, active_ingredient = fresh.active_ingredient, manufacturer_id = fresh.manufacturer_id,
           ms_registration = fresh.ms_registration, controlled_class = fresh.controlled_class, ncm = fresh.ncm, cest = fresh.cest,
           search_text = fresh.search_text, external_hash = fresh.external_hash, tax_origin = fresh.tax_origin,
           brand = fresh.brand, department = fresh.department
     WHERE cp.id = current_item.id;
  ELSE
    -- Vinculado: a próxima volta da tributação busca este item de novo.
    UPDATE public.catalog_tax_fetch f SET item_hash = NULL WHERE f.catalog_product_id = current_item.id AND f.deleted_at IS NULL;
  END IF;
  PERFORM app.product_catalog_event(target, 'refreshed', current_item.id, NULL);
  RETURN pg_catalog.jsonb_build_object(
    'item_id', current_item.id,
    'external_id', pg_catalog.substr(fresh.source_key, 10),
    'targets', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('state', x.state, 'branch_id', x.branch_id) ORDER BY x.state)
        FROM (
          SELECT DISTINCT ON (b.state) b.state::text AS state, b.id AS branch_id
            FROM public.company c
            JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL AND b.state IS NOT NULL
            JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
           WHERE c.economic_group_id = target.economic_group_id AND c.deleted_at IS NULL
           ORDER BY b.state, b.created_at, b.id
        ) x
    ), '[]'::jsonb)
  );
END;
$$;

-- Chave cifrada de uma filial (para a API buscar a tributação da cópia bloqueada). Só a rotina.
CREATE FUNCTION app.catalog_branch_key(p_branch_id uuid) RETURNS bytea
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  value bytea;
BEGIN
  PERFORM app.require_catalog_worker();
  SELECT k.encrypted_key INTO value FROM public.branch_catalog_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL;
  RETURN value;
END;
$$;

-- Voltar a seguir o Catálogo: o produto bloqueado volta ao item (já gravado pela API); a cópia sai.
CREATE FUNCTION app.product_catalog_unblock(p_product_id uuid, p_item_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.product_catalog_target(p_product_id);
  current_item public.catalog_product;
  fresh public.catalog_product;
BEGIN
  SELECT * INTO current_item FROM public.catalog_product cp WHERE cp.id = target.catalog_product_id AND cp.deleted_at IS NULL;
  SELECT * INTO fresh FROM public.catalog_product cp WHERE cp.id = p_item_id AND cp.deleted_at IS NULL;
  -- Só a cópia bloqueada tem origem (copy_of): vinculado e desvinculado não passam daqui.
  IF fresh.id IS NULL OR fresh.source_key IS DISTINCT FROM current_item.copy_of THEN
    RAISE EXCEPTION 'Este produto não segue o Catálogo.' USING ERRCODE = 'FA232', DETAIL = 'Voltar a seguir sem bloqueio.';
  END IF;
  PERFORM app.product_catalog_switch(target.id, fresh.id);
  UPDATE public.catalog_product SET deleted_at = pg_catalog.clock_timestamp() WHERE id = current_item.id;
  PERFORM app.product_catalog_event(target, 'unblocked', fresh.id, current_item.id);
END;
$$;

-- Atualizar em lote: a tributação de todos os vinculados do grupo é buscada de novo (a API busca a
-- lista do Catálogo antes). Cada produto ganha o registro na auditoria. Devolve quantos.
CREATE FUNCTION app.catalog_refresh_linked() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  total integer;
BEGIN
  UPDATE public.catalog_tax_fetch f SET item_hash = NULL
    FROM public.product p
    JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
   WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND f.catalog_product_id = cp.id AND f.deleted_at IS NULL;
  INSERT INTO public.product_catalog_event (economic_group_id, product_id, kind, source, catalog_product_id, user_id)
  SELECT p.economic_group_id, p.id, 'refreshed', 'manual', cp.id, app.current_user_id()
    FROM public.product p
    JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.deleted_at IS NULL
     AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
   WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL;
  GET DIAGNOSTICS total = ROW_COUNT;
  RETURN total;
END;
$$;

REVOKE ALL ON FUNCTION app.catalog_copy_item(uuid, uuid, text, text), app.catalog_copy_details(uuid, uuid),
  app.product_catalog_target(uuid), app.product_catalog_event(public.product, text, uuid, uuid),
  app.product_catalog_switch(uuid, uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.product_catalog_block(uuid), app.product_catalog_detach(uuid), app.product_catalog_state(uuid),
  app.product_catalog_refreshed(uuid, uuid), app.catalog_branch_key(uuid), app.product_catalog_unblock(uuid, uuid),
  app.catalog_refresh_linked() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_catalog_block(uuid), app.product_catalog_detach(uuid), app.product_catalog_state(uuid),
  app.product_catalog_refreshed(uuid, uuid), app.catalog_branch_key(uuid), app.product_catalog_unblock(uuid, uuid),
  app.catalog_refresh_linked() TO farmaerp_app;

CREATE OR REPLACE FUNCTION app.guard_catalog_link() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  target public.catalog_product;
BEGIN
  IF NEW.catalog_product_id IS NULL OR (TG_OP = 'UPDATE' AND NEW.catalog_product_id IS NOT DISTINCT FROM OLD.catalog_product_id) THEN
    RETURN NEW;
  END IF;
  SELECT * INTO target FROM public.catalog_product cp WHERE cp.id = NEW.catalog_product_id;
  IF target.external_pending OR target.external_removed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Este item do Catálogo ainda não pode ser vinculado.'
      USING ERRCODE = 'FA226', DETAIL = CASE WHEN target.external_pending THEN 'Pendente no Catálogo.' ELSE 'Fora do Catálogo.' END;
  END IF;
  -- A cópia própria de um produto (bloqueado ou desvinculado) não serve para outro.
  IF target.copy_product_id IS NOT NULL AND target.copy_product_id <> NEW.id THEN
    RAISE EXCEPTION 'Este item é a cópia própria de outro produto.' USING ERRCODE = 'FA233', DETAIL = 'Cópia de outro produto.';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION app.log_product_catalog_link() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  previous uuid := CASE WHEN TG_OP = 'UPDATE' THEN OLD.catalog_product_id END;
  lookup jsonb;
BEGIN
  IF NEW.catalog_product_id IS NOT DISTINCT FROM previous THEN
    RETURN NULL;
  END IF;
  -- Bloquear, desvincular e voltar a seguir registram o próprio evento.
  IF pg_catalog.current_setting('app.catalog_copy', true) = 'on' THEN
    RETURN NULL;
  END IF;
  -- Cadastro novo: a busca que levou ao item vem antes do vínculo.
  IF TG_OP = 'INSERT' THEN
    lookup := NULLIF(pg_catalog.current_setting('app.catalog_lookup', true), '')::jsonb;
    IF lookup IS NOT NULL THEN
      -- Na automática, o item achado é o próprio item vinculado.
      INSERT INTO public.product_catalog_event (
        economic_group_id, product_id, kind, query, result_count, catalog_product_id, user_id
      ) VALUES (
        NEW.economic_group_id, NEW.id,
        CASE WHEN lookup ->> 'kind' = 'lookup' THEN 'lookup' ELSE 'search' END,
        pg_catalog.left(pg_catalog.btrim(lookup ->> 'query'), 200),
        GREATEST((lookup ->> 'resultCount')::integer, 0),
        CASE WHEN lookup ->> 'kind' = 'lookup' THEN NEW.catalog_product_id END,
        app.current_user_id()
      );
    END IF;
  END IF;
  INSERT INTO public.product_catalog_event (
    economic_group_id, product_id, kind, source, catalog_product_id, previous_catalog_product_id, user_id
  ) VALUES (
    NEW.economic_group_id, NEW.id,
    CASE WHEN NEW.catalog_product_id IS NULL THEN 'unlinked'
         WHEN previous IS NULL THEN 'linked'
         ELSE 'changed' END,
    app.catalog_source(), NEW.catalog_product_id, previous, app.current_user_id()
  );
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION app.search_catalog(p_query text, p_limit integer DEFAULT 20)
RETURNS TABLE (
  id uuid, name text, active_ingredient text, manufacturer text, ms_registration text,
  controlled_class text, ncm text, cest text, barcodes text[], product_id uuid, pending boolean,
  brand text, department text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw
  )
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
    FROM public.catalog_product cp
   CROSS JOIN input
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
   WHERE cp.deleted_at IS NULL AND cp.external_removed_at IS NULL AND cp.copy_kind IS NULL
     AND input.raw <> ''
     AND (
       -- A primeira condição é a que o índice consegue usar.
       (cp.search_text LIKE input.patterns[1] AND cp.search_text LIKE ALL (input.patterns))
       OR EXISTS (
         SELECT 1 FROM public.catalog_product_barcode exact
          WHERE exact.catalog_product_id = cp.id AND exact.code = input.raw AND exact.deleted_at IS NULL
       )
     )
   ORDER BY cp.external_pending, cp.name, cp.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 50)
$$;

CREATE OR REPLACE FUNCTION app.tax_coverage()
RETURNS TABLE (branch_id uuid, products_total bigint, products_missing bigint, catalog_waiting bigint, catalog_problems bigint, has_catalog_key boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, COUNT(p.id),
         COUNT(p.id) FILTER (WHERE NOT EXISTS (
           SELECT 1 FROM public.catalog_product_tax t
            WHERE t.catalog_product_id = p.catalog_product_id AND t.tax_regime = c.tax_regime AND t.state = b.state
              AND t.valid_from <= app.local_today() AND t.deleted_at IS NULL
         )),
         -- Vinculados ao Catálogo e ainda sem a primeira busca neste estado.
         COUNT(p.id) FILTER (WHERE p.catalog_product_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.catalog_product cp
            WHERE cp.id = p.catalog_product_id AND cp.source_key LIKE 'catalogo:%'
         ) AND NOT EXISTS (
           SELECT 1 FROM public.catalog_tax_fetch f
            WHERE f.catalog_product_id = p.catalog_product_id AND f.state = b.state AND f.deleted_at IS NULL
         )),
         COUNT(p.id) FILTER (WHERE EXISTS (
           SELECT 1 FROM public.catalog_tax_fetch f
            WHERE f.catalog_product_id = p.catalog_product_id AND f.state = b.state AND f.deleted_at IS NULL AND f.status <> 'ok'
              AND (f.status <> 'no_reform' OR c.ibs_cbs_enabled)
         )),
         EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = b.id AND k.deleted_at IS NULL)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
    LEFT JOIN public.product_branch_status s ON s.branch_id = b.id AND s.deleted_at IS NULL AND s.status <> 'inactive'
    LEFT JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.manage', b.id)
          OR app.has_permission('fiscal.certificate', b.id))
   GROUP BY b.id
$$;
