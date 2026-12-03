-- Up Migration

-- Importação: um item do Catálogo que ainda não pode ser ligado (pendente, por exemplo) recusava a nota
-- inteira. Agora o produto entra sem ligação, que pode ser feita depois na tela dele.
CREATE OR REPLACE FUNCTION app.import_product(p_group_id uuid, p_item jsonb, p_emitted_at timestamptz) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  legacy text := app.import_text(p_item ->> 'code', 60);
  gtin text := NULLIF(p_item ->> 'gtin', '');
  found_id uuid;
  catalog_id uuid;
  barcode text;
  internal boolean := false;
  price numeric := pg_catalog.round(COALESCE((p_item ->> 'unit_price')::numeric, 0), 2);
BEGIN
  IF legacy IS NULL THEN
    RAISE EXCEPTION 'A nota não pôde ser importada.' USING ERRCODE = 'FA743', DETAIL = 'Item sem código do produto.';
  END IF;
  SELECT p.id INTO found_id FROM public.product p
   WHERE p.economic_group_id = p_group_id AND p.legacy_code = legacy AND p.deleted_at IS NULL;
  IF found_id IS NOT NULL THEN
    RETURN found_id;
  END IF;
  IF gtin IS NOT NULL AND NOT app.is_valid_gtin(gtin) THEN
    gtin := NULL;
  END IF;
  IF gtin IS NOT NULL THEN
    -- Só o item que pode ser ligado (guard_catalog_link): pendente, fora do Catálogo ou cópia própria de
    -- outro produto fica de fora, e o produto nasce sem ligação.
    SELECT cb.catalog_product_id INTO catalog_id
      FROM public.catalog_product_barcode cb
      JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
     WHERE cb.code = gtin AND cb.deleted_at IS NULL
       AND NOT cp.external_pending AND cp.external_removed_at IS NULL AND cp.copy_product_id IS NULL
     LIMIT 1;
    -- O Catálogo já ligado a outro produto do grupo não liga de novo.
    IF EXISTS (SELECT 1 FROM public.product p WHERE p.economic_group_id = p_group_id AND p.catalog_product_id = catalog_id AND p.deleted_at IS NULL) THEN
      catalog_id := NULL;
    END IF;
  END IF;
  INSERT INTO public.product (economic_group_id, catalog_product_id, display_name, legacy_code, own_ncm, own_cest)
  VALUES (
    p_group_id, catalog_id, COALESCE(app.import_text(p_item ->> 'name', 120), 'Produto ' || legacy), legacy,
    CASE WHEN p_item ->> 'ncm' ~ '^[0-9]{8}$' THEN p_item ->> 'ncm' END,
    CASE WHEN p_item ->> 'cest' ~ '^[0-9]{7}$' THEN p_item ->> 'cest' END
  ) RETURNING id INTO found_id;

  -- Código de barras principal: o GTIN, se livre no grupo; senão o código anterior, como interno.
  IF gtin IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.product_barcode pb WHERE pb.economic_group_id = p_group_id AND pb.code = gtin AND pb.deleted_at IS NULL
  ) THEN
    barcode := gtin;
  ELSE
    barcode := pg_catalog.left(pg_catalog.regexp_replace(legacy, '[^0-9A-Za-z]', '', 'g'), 28);
    internal := true;
    IF barcode = '' OR EXISTS (
      SELECT 1 FROM public.product_barcode pb WHERE pb.economic_group_id = p_group_id AND pb.code = barcode AND pb.deleted_at IS NULL
    ) THEN
      barcode := 'IM' || pg_catalog.left(pg_catalog.replace(found_id::text, '-', ''), 26);
    END IF;
  END IF;
  PERFORM app.insert_product_barcode(p_group_id, found_id, barcode, internal, true, true, true, NULL, NULL);
  IF price > 0 THEN
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
    VALUES (p_group_id, found_id, NULL, price, 'Importado da nota');
  END IF;
  RETURN found_id;
END;
$$;
