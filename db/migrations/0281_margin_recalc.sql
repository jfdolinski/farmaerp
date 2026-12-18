-- Up Migration

-- Margens gravadas erradas pela importação de produtos: quando a planilha trazia o markup do sistema
-- anterior, a margem saía do markup e não do preço de venda, e as duas coisas nem sempre batiam (e a
-- importação das NFC-e mudava o preço sem mexer na margem). A partir daqui:
--   * a importação grava a margem pelo preço de venda e o custo; o markup só calcula o preço quando a
--     linha vem sem preço;
--   * a importação das NFC-e, quando muda o preço da rede, recalcula a margem junto;
--   * as margens em vigor (rede e filiais) são recalculadas uma vez pelo preço atual e o custo de
--     referência. Margem é histórico: o recálculo grava uma linha nova, nada é apagado.
-- O markup da tela sai da margem, então fica certo junto.

CREATE OR REPLACE FUNCTION app.import_product_row(p_group_id uuid, p_row jsonb)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_reason CONSTANT text := 'Importação de planilha';
  v_legacy text := NULLIF(pg_catalog.btrim(p_row ->> 'legacy_code'), '');
  v_barcode text := NULLIF(pg_catalog.btrim(p_row ->> 'barcode'), '');
  v_name text := NULLIF(pg_catalog.btrim(p_row ->> 'name'), '');
  v_department text := NULLIF(pg_catalog.btrim(p_row ->> 'department'), '');
  v_manufacturer text := NULLIF(pg_catalog.btrim(p_row ->> 'manufacturer'), '');
  v_cost numeric := app.import_number(p_row ->> 'cost', 'Preço de custo', 6);
  v_markup numeric := app.import_number(p_row ->> 'markup', 'Margem de lucro (markup)', 4);
  v_price numeric := app.import_number(p_row ->> 'price', 'Preço de venda', 2);
  v_margin numeric;
  v_internal boolean := false;
  v_product public.product;
  v_category uuid;
  v_current_department uuid;
  v_current_price numeric;
  v_current record;
  v_result text := 'unchanged';
BEGIN
  IF v_legacy IS NULL THEN
    RAISE EXCEPTION 'A linha está sem o código anterior.' USING ERRCODE = 'FA530', DETAIL = 'Linha sem a chave da importação.';
  END IF;

  IF v_cost < 0 THEN
    RAISE EXCEPTION 'Um valor da planilha não é um número válido.' USING ERRCODE = 'FA532', DETAIL = 'Preço de custo';
  END IF;
  IF v_price < 0 THEN
    RAISE EXCEPTION 'Um valor da planilha não é um número válido.' USING ERRCODE = 'FA532', DETAIL = 'Preço de venda';
  END IF;
  -- Preço zero é "sem preço": o produto entra e o preço fica para depois.
  v_price := NULLIF(v_price, 0);
  -- Markup de -100% ou menos não dá preço: com o preço na linha, vale o preço e a margem fica zero.
  IF v_markup <= -100 THEN
    IF v_price IS NULL THEN
      RAISE EXCEPTION 'Um valor da planilha não é um número válido.' USING ERRCODE = 'FA532', DETAIL = 'Margem de lucro (markup)';
    END IF;
    v_markup := 0;
  END IF;
  -- Código de barras que não é EAN/GTIN válido (código próprio do sistema anterior) entra como
  -- código interno, só com letras e números.
  IF v_barcode IS NOT NULL AND NOT app.is_valid_gtin(v_barcode) THEN
    v_internal := true;
    v_barcode := NULLIF(pg_catalog.right(pg_catalog.regexp_replace(v_barcode, '[^0-9]', '', 'g'), 13), '');
  END IF;

  -- A margem gravada é sempre a que o preço de venda dá sobre o custo. O markup da planilha só serve
  -- para calcular o preço quando a linha vem sem preço (o markup do sistema anterior nem sempre bate
  -- com o preço que ele praticava). Venda abaixo do custo fica com margem zero: o cadastro não guarda
  -- margem negativa.
  IF v_price IS NULL AND v_markup IS NOT NULL AND v_cost > 0 THEN
    v_price := pg_catalog.round(v_cost * (1 + v_markup / 100), 2);
  END IF;
  IF v_cost > 0 AND v_price > 0 THEN
    v_margin := LEAST(GREATEST(pg_catalog.round((v_price - v_cost) / v_price * 100, 2), 0), 99.99);
  ELSIF v_markup IS NOT NULL THEN
    v_margin := LEAST(GREATEST(pg_catalog.round(v_markup / (100 + v_markup) * 100, 2), 0), 99.99);
  END IF;
  IF v_price <= 0 THEN
    RAISE EXCEPTION 'Um valor da planilha não é um número válido.' USING ERRCODE = 'FA532', DETAIL = 'Preço de venda';
  END IF;

  SELECT * INTO v_product FROM public.product p
   WHERE p.economic_group_id = p_group_id AND p.legacy_code = v_legacy AND p.deleted_at IS NULL
   FOR UPDATE;

  IF v_product.id IS NULL THEN
    IF v_name IS NULL THEN
      RAISE EXCEPTION 'O produto novo está sem a descrição.' USING ERRCODE = 'FA531', DETAIL = 'Linha de produto novo sem descrição.';
    END IF;
    IF v_department IS NOT NULL THEN
      v_category := app.import_department_subcategory(p_group_id, v_department);
    END IF;
    v_product.id := app.create_product(pg_catalog.jsonb_build_object(
      -- Sem código de barras, o código anterior vira o código interno (só letras e números cabem nele).
      'displayName', v_name,
      'barcode', v_barcode, 'barcodeFromCode', v_barcode IS NULL,
      'barcodeIsInternal', v_barcode IS NULL OR v_internal,
      'ownManufacturer', v_manufacturer, 'categoryId', v_category
    ));
    UPDATE public.product p SET legacy_code = v_legacy WHERE p.id = v_product.id;
    v_result := 'created';
  ELSE
    IF v_department IS NOT NULL THEN
      SELECT dep.id INTO v_current_department
        FROM public.product_category sub
        JOIN public.product_category cat ON cat.id = sub.parent_id
        JOIN public.product_category dep ON dep.id = cat.parent_id
       WHERE sub.id = v_product.category_id;
      IF v_current_department IS NULL OR NOT EXISTS (
        SELECT 1 FROM public.product_category dep
         WHERE dep.id = v_current_department AND pg_catalog.lower(dep.name) = pg_catalog.lower(v_department)
      ) THEN
        v_category := app.import_department_subcategory(p_group_id, v_department);
      END IF;
    END IF;
    -- O fabricante próprio só existe no produto sem Catálogo (o do Catálogo vem de lá).
    UPDATE public.product p
       SET display_name = COALESCE(v_name, p.display_name),
           own_manufacturer = CASE WHEN p.catalog_product_id IS NULL THEN COALESCE(v_manufacturer, p.own_manufacturer) ELSE p.own_manufacturer END,
           category_id = COALESCE(v_category, p.category_id)
     WHERE p.id = v_product.id
       AND (p.display_name IS DISTINCT FROM COALESCE(pg_catalog.upper(v_name), p.display_name)
         OR (p.catalog_product_id IS NULL AND p.own_manufacturer IS DISTINCT FROM COALESCE(pg_catalog.upper(v_manufacturer), p.own_manufacturer))
         OR p.category_id IS DISTINCT FROM COALESCE(v_category, p.category_id));
    IF FOUND THEN
      v_result := 'updated';
    END IF;
    IF v_barcode IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.product_barcode b WHERE b.product_id = v_product.id AND b.code = app.normalize_barcode(v_barcode) AND b.deleted_at IS NULL
    ) THEN
      PERFORM app.add_barcode(v_product.id, pg_catalog.jsonb_build_object('code', v_barcode, 'isInternal', v_internal));
      v_result := 'updated';
    END IF;
  END IF;

  IF v_price IS NOT NULL THEN
    SELECT pp.price INTO v_current_price FROM public.product_price pp
     WHERE pp.product_id = v_product.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
     ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1;
    IF v_current_price IS DISTINCT FROM v_price THEN
      PERFORM app.set_product_price(v_product.id, NULL, v_price, v_reason);
      IF v_result = 'unchanged' THEN v_result := 'updated'; END IF;
    END IF;
  END IF;

  IF v_cost IS NOT NULL OR v_margin IS NOT NULL THEN
    SELECT pp.margin_percent, pp.reference_cost INTO v_current FROM public.product_pricing pp
     WHERE pp.product_id = v_product.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
     ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1;
    v_margin := COALESCE(v_margin, v_current.margin_percent);
    v_cost := COALESCE(v_cost, v_current.reference_cost);
    IF v_current.margin_percent IS DISTINCT FROM v_margin OR v_current.reference_cost IS DISTINCT FROM v_cost THEN
      PERFORM app.set_product_pricing(v_product.id, NULL, v_margin, v_cost, v_reason);
      IF v_result = 'unchanged' THEN v_result := 'updated'; END IF;
    END IF;
  END IF;
  RETURN v_result;
END;
$function$;

-- Recalcula a margem em vigor pelo preço atual: a última margem do produto na rede e em cada filial.
-- Preço da filial é o preço próprio dela, se tiver; senão, o da rede. Sem custo de referência ou sem
-- preço, fica como está. Venda abaixo do custo fica com margem zero (o cadastro não guarda margem
-- negativa). Grava linha nova no histórico só onde a margem muda. Produto vazio: todos.
CREATE FUNCTION app.refresh_product_margins(p_product_id uuid, p_reason text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_count integer;
BEGIN
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  SELECT cur.economic_group_id, cur.product_id, cur.branch_id, calc.margin, cur.reference_cost, p_reason, NULL
    FROM (
      SELECT DISTINCT ON (pp.product_id, pp.branch_id) pp.*
        FROM public.product_pricing pp
       WHERE pp.deleted_at IS NULL AND (p_product_id IS NULL OR pp.product_id = p_product_id)
       ORDER BY pp.product_id, pp.branch_id, pp.created_at DESC, pp.id DESC
    ) cur
    CROSS JOIN LATERAL (
      SELECT COALESCE(
               CASE WHEN cur.branch_id IS NOT NULL THEN (
                 SELECT pr.price FROM public.product_price pr
                  WHERE pr.product_id = cur.product_id AND pr.branch_id = cur.branch_id AND pr.deleted_at IS NULL
                  ORDER BY pr.created_at DESC, pr.id DESC LIMIT 1) END,
               app.network_price(cur.product_id)) AS price
    ) price
    CROSS JOIN LATERAL (
      SELECT LEAST(GREATEST(pg_catalog.round((price.price - cur.reference_cost) / price.price * 100, 2), 0), 99.99) AS margin
    ) calc
   WHERE cur.reference_cost > 0
     AND price.price > 0
     AND cur.margin_percent IS DISTINCT FROM calc.margin;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

REVOKE ALL ON FUNCTION app.refresh_product_margins(uuid, text) FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.import_price_from_sale_item()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_sale public.imported_sale;
  v_mark public.product_import_price_mark;
  v_price numeric := pg_catalog.round(NEW.unit_price, 2);
  v_current numeric;
BEGIN
  SELECT * INTO v_sale FROM public.imported_sale s WHERE s.id = NEW.imported_sale_id;
  IF v_sale.model <> '65' OR v_price IS NULL OR v_price <= 0 THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_mark FROM public.product_import_price_mark m
   WHERE m.product_id = NEW.product_id AND m.branch_id IS NULL AND m.deleted_at IS NULL
   FOR UPDATE;
  IF v_mark.id IS NOT NULL AND v_mark.last_emitted_at >= v_sale.emitted_at THEN
    RETURN NULL;
  END IF;
  IF v_mark.id IS NULL THEN
    INSERT INTO public.product_import_price_mark (economic_group_id, product_id, branch_id, last_emitted_at, last_sale_id)
    VALUES (v_sale.economic_group_id, NEW.product_id, NULL, v_sale.emitted_at, v_sale.id);
  ELSE
    UPDATE public.product_import_price_mark m SET last_emitted_at = v_sale.emitted_at, last_sale_id = v_sale.id WHERE m.id = v_mark.id;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.product_price pp
     WHERE pp.product_id = NEW.product_id AND pp.branch_id IS NULL
       AND pp.deleted_at IS NULL AND pp.imported_sale_id IS NULL
       AND pg_catalog.upper(pp.reason) IS DISTINCT FROM 'IMPORTADO DA NOTA'
       AND pp.created_at > v_sale.emitted_at
  ) THEN
    RETURN NULL;
  END IF;
  v_current := app.network_price(NEW.product_id);
  IF v_current = v_price THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason, imported_sale_id)
  VALUES (
    v_sale.economic_group_id, NEW.product_id, NULL, v_price,
    pg_catalog.format('NFC-e %s série %s de %s (%s)', v_sale.number, v_sale.series,
      pg_catalog.to_char(v_sale.emitted_at AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'),
      COALESCE('era R$ ' || pg_catalog.replace(pg_catalog.to_char(v_current, 'FM999999990.00'), '.', ','), 'sem preço')),
    v_sale.id
  );
  -- A margem acompanha o preço novo (rede e filiais que usam o preço da rede).
  PERFORM app.refresh_product_margins(NEW.product_id, 'Margem pelo preço da NFC-e importada');
  RETURN NULL;
END;
$function$;


-- Recálculo de todas as margens em vigor, uma vez.
SELECT app.refresh_product_margins(NULL, 'Recálculo da margem pelo preço atual');
