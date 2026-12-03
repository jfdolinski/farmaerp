-- Up Migration

-- Importação do cadastro de produtos por planilha (primeiro modelo).
--   Colunas: código anterior, código de barras, descrição, departamento, fabricante, preço de custo,
--   margem de lucro (markup) e preço de venda.
--   * A chave é o código anterior (o do sistema de onde o cadastro vem): se já existe um produto com
--     ele, a linha atualiza; senão, cria. O código do Suri continua sendo dado pelo Suri.
--   * Campo em branco não apaga o que já está no cadastro.
--   * Sem código de barras, o produto novo entra com o código anterior como código interno.
--   * Departamento que não existe é criado, com a categoria e a subcategoria "Geral" (o produto
--     precisa de uma subcategoria). Produto que já está no departamento não muda de subcategoria.
--   * Custo e markup vão para o custo de referência e a margem do cadastro, na rede. O cadastro
--     guarda a margem sobre o preço, então o markup (sobre o custo) é convertido:
--     margem = markup ÷ (100 + markup). Sem markup, a margem sai do custo e do preço.
--   * Preço de venda é o da rede. Sem ele, com custo e markup, o preço é custo × (1 + markup).
--   * Cada linha vale por si: a que tem erro fica de fora, com o motivo, e as outras entram.
--   * Conferir (p_apply falso) faz tudo e desfaz no fim: mostra o que aconteceria, sem gravar.

-- Número da planilha (a API já troca a vírgula por ponto). Vazio devolve vazio.
CREATE FUNCTION app.import_number(p_text text, p_field text, p_decimals integer) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_text text := NULLIF(pg_catalog.btrim(p_text), '');
BEGIN
  IF v_text IS NULL THEN
    RETURN NULL;
  END IF;
  IF v_text !~ '^[0-9]{1,9}(\.[0-9]{1,6})?$' THEN
    RAISE EXCEPTION 'Um valor da planilha não é um número válido.' USING ERRCODE = 'FA532', DETAIL = p_field;
  END IF;
  RETURN pg_catalog.round(v_text::numeric, p_decimals);
END;
$$;

-- Subcategoria "Geral" do departamento, criando o que faltar.
CREATE FUNCTION app.import_department_subcategory(p_group_id uuid, p_name text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_parent uuid;
  v_id uuid;
  v_level integer;
  v_name text;
BEGIN
  FOR v_level IN 1..3 LOOP
    v_name := CASE WHEN v_level = 1 THEN pg_catalog.btrim(p_name) ELSE 'Geral' END;
    SELECT c.id INTO v_id FROM public.product_category c
     WHERE c.economic_group_id = p_group_id AND c.level = v_level AND c.parent_id IS NOT DISTINCT FROM v_parent
       AND pg_catalog.lower(c.name) = pg_catalog.lower(v_name) AND c.deleted_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.product_category (economic_group_id, parent_id, level, name)
      VALUES (p_group_id, v_parent, v_level, v_name) RETURNING id INTO v_id;
    END IF;
    v_parent := v_id;
  END LOOP;
  RETURN v_id;
END;
$$;

-- Uma linha da planilha. Devolve created, updated ou unchanged.
CREATE FUNCTION app.import_product_row(p_group_id uuid, p_row jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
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

  -- Markup sobre o custo vira margem sobre o preço; sem markup, a margem que o preço dá sobre o custo.
  IF v_markup IS NOT NULL THEN
    v_margin := pg_catalog.round(v_markup / (100 + v_markup) * 100, 2);
    IF v_price IS NULL AND v_cost IS NOT NULL THEN
      v_price := pg_catalog.round(v_cost * (1 + v_markup / 100), 2);
    END IF;
  ELSIF v_cost > 0 AND v_price >= v_cost THEN
    v_margin := pg_catalog.round((v_price - v_cost) / v_price * 100, 2);
  END IF;
  IF v_price = 0 THEN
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
      'barcode', COALESCE(v_barcode, pg_catalog.left(pg_catalog.regexp_replace(v_legacy, '[^0-9A-Za-z]', '', 'g'), 30)),
      'barcodeIsInternal', v_barcode IS NULL,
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
       AND (p.display_name IS DISTINCT FROM COALESCE(v_name, p.display_name)
         OR (p.catalog_product_id IS NULL AND p.own_manufacturer IS DISTINCT FROM COALESCE(v_manufacturer, p.own_manufacturer))
         OR p.category_id IS DISTINCT FROM COALESCE(v_category, p.category_id));
    IF FOUND THEN
      v_result := 'updated';
    END IF;
    IF v_barcode IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.product_barcode b WHERE b.product_id = v_product.id AND b.code = v_barcode AND b.deleted_at IS NULL
    ) THEN
      PERFORM app.add_barcode(v_product.id, pg_catalog.jsonb_build_object('code', v_barcode));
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
$$;

-- A planilha inteira. p_rows: [{line, legacy_code, barcode, name, department, manufacturer, cost,
-- markup, price}]. Devolve as contagens e as linhas com erro (as 500 primeiras), cada uma com o
-- código do erro (ou a regra do banco que barrou), para a API mostrar a mensagem do catálogo.
CREATE FUNCTION app.import_products(p_rows jsonb, p_apply boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.require_products_manage();
  v_row jsonb;
  v_action text;
  v_created integer := 0;
  v_updated integer := 0;
  v_unchanged integer := 0;
  v_failed integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_state text;
  v_constraint text;
  v_message text;
  v_detail text;
  v_done integer := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Bloco vazio ou com mais de 5.000 linhas.';
  END IF;
  -- Preço, custo e margem pedem a permissão de preço; sem ela, nenhuma linha passaria.
  IF NOT app.has_permission('products.price', NULL) AND EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_rows) r
     WHERE COALESCE(pg_catalog.btrim(r ->> 'cost'), '') <> '' OR COALESCE(pg_catalog.btrim(r ->> 'markup'), '') <> ''
        OR COALESCE(pg_catalog.btrim(r ->> 'price'), '') <> ''
  ) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Importação com preço sem products.price na rede.';
  END IF;

  BEGIN
    FOR v_row IN SELECT r FROM pg_catalog.jsonb_array_elements(p_rows) r LOOP
      BEGIN
        v_action := app.import_product_row(v_group, v_row);
        IF v_action = 'created' THEN v_created := v_created + 1;
        ELSIF v_action = 'updated' THEN v_updated := v_updated + 1;
        ELSE v_unchanged := v_unchanged + 1;
        END IF;
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_constraint = CONSTRAINT_NAME,
                                v_message = MESSAGE_TEXT, v_detail = PG_EXCEPTION_DETAIL;
        -- Erro que não é de dado (falta de conexão, bloqueio, defeito): a importação inteira para.
        IF v_state !~ '^(FA[0-9]{3}|23[0-9A-Z]{3}|22[0-9A-Z]{3})$' THEN
          RAISE;
        END IF;
        v_failed := v_failed + 1;
        IF v_failed <= 500 THEN
          v_errors := v_errors || pg_catalog.jsonb_build_object(
            'line', v_row -> 'line', 'legacy_code', pg_catalog.left(v_row ->> 'legacy_code', 60),
            'sqlstate', v_state, 'constraint', NULLIF(v_constraint, ''),
            'detail', CASE WHEN v_state = 'FA532' THEN v_detail END
          );
        END IF;
      END;
      -- Carga grande em base ainda vazia: sem estatística nova o planejador varre as tabelas inteiras a
      -- cada linha e o tempo cresce com o quadrado do arquivo. Atualiza no começo e a cada 2.000 linhas.
      v_done := v_done + 1;
      IF v_done IN (200, 1000) OR v_done % 2000 = 0 THEN
        ANALYZE public.product, public.product_barcode, public.product_price, public.product_pricing,
                public.product_branch_status, public.product_label_event, public.sync_change,
                public.product_category;
      END IF;
    END LOOP;
    IF NOT p_apply THEN
      -- Só conferência: desfaz tudo o que as linhas gravaram. Sinal interno, capturado logo abaixo:
      -- nunca chega ao operador, por isso não é um código do catálogo.
      RAISE EXCEPTION SQLSTATE 'ZZPRV';
    END IF;
  EXCEPTION WHEN SQLSTATE 'ZZPRV' THEN
    NULL;
  END;

  RETURN pg_catalog.jsonb_build_object(
    'applied', p_apply, 'total', pg_catalog.jsonb_array_length(p_rows),
    'created', v_created, 'updated', v_updated, 'unchanged', v_unchanged, 'failed', v_failed, 'errors', v_errors
  );
END;
$$;
GRANT EXECUTE ON FUNCTION app.import_products(jsonb, boolean) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
