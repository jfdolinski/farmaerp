-- Up Migration

-- Vínculo com o Catálogo de produto com fabricante próprio (22/12/2026). O banco não aceita os dois
-- juntos (product_manufacturer_source_check), e só o vínculo à mão limpava o fabricante próprio: o
-- automático (0283, 0307, 0308) era recusado em silêncio e o "Refazer vínculos" (0309) falhava inteiro.

-- 0148 com o fabricante: vinculou, o fabricante próprio sai.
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
  -- Com Catálogo, o fabricante é o do Catálogo (product_manufacturer_source_check): o próprio sai junto
  -- com o vínculo, em qualquer caminho (à mão, na hora, ao abrir a tela, rotina do dia e plataforma).
  IF TG_OP = 'UPDATE' THEN
    NEW.own_manufacturer := NULL;
  END IF;
  RETURN NEW;
END;
$$;

-- 0309 com o fabricante guardado na retirada e o recusado sem derrubar os outros.
CREATE OR REPLACE FUNCTION app.catalog_relink(p_group_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_unlinked integer;
  v_relinked integer := 0;
  v_without integer;
  v_has_key boolean;
  v_pair record;
  v_pairs jsonb;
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
  -- O fabricante do Catálogo fica como o próprio: quem não voltar a vincular não perde o fabricante.
  UPDATE public.product p SET catalog_product_id = NULL,
         own_manufacturer = (
           SELECT NULLIF(pg_catalog.btrim(m.name), '') FROM public.catalog_product cp
             JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
            WHERE cp.id = p.catalog_product_id)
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
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('p', r.product_id, 'i', r.item_id))
      INTO v_pairs FROM ranked r WHERE r.position = 1;
    BEGIN
      UPDATE public.product p SET catalog_product_id = (r.pair ->> 'i')::uuid
        FROM pg_catalog.jsonb_array_elements(v_pairs) AS r(pair)
       WHERE p.id = (r.pair ->> 'p')::uuid AND p.catalog_product_id IS NULL;
      GET DIAGNOSTICS v_relinked = ROW_COUNT;
    EXCEPTION WHEN OTHERS THEN
      -- Um produto que o banco recusa não derruba o cliente inteiro: um por um, e o recusado fica sem Catálogo.
      v_relinked := 0;
      FOR v_pair IN SELECT (r.pair ->> 'p')::uuid AS product_id, (r.pair ->> 'i')::uuid AS item_id
                      FROM pg_catalog.jsonb_array_elements(v_pairs) AS r(pair)
      LOOP
        BEGIN
          UPDATE public.product p SET catalog_product_id = v_pair.item_id
           WHERE p.id = v_pair.product_id AND p.catalog_product_id IS NULL;
          IF FOUND THEN
            v_relinked := v_relinked + 1;
          END IF;
        EXCEPTION WHEN OTHERS THEN
          NULL;
        END;
      END LOOP;
    END;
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
