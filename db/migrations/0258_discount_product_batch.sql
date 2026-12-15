-- Novo desconto por produto em lote (retaguarda, Descontos > Novo desconto com "Vale para: Produto").
-- A tela lê os códigos de barras um a um, mostra o produto e o preço da rede, e grava todas as
-- promoções de uma vez: tudo ou nada. Cada linha é uma promoção do produto, com percentual ou preço
-- promocional, do início do primeiro dia ao fim do último (horário de Brasília).

-- Produto pelo código interno ou de barras, com o preço da rede (vazio: não achou).
CREATE FUNCTION app.discount_product(p_lookup text) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p.id, 'code', p.code, 'name', p.display_name,
    'barcode', (SELECT b.code FROM public.product_barcode b
                 WHERE b.product_id = p.id AND b.deleted_at IS NULL
                 ORDER BY (b.code = pg_catalog.btrim(p_lookup)) DESC, b.created_at, b.id LIMIT 1),
    'price', app.network_price(p.id)
  )
    FROM public.product p
   WHERE p.id = app.find_product_id(p_lookup)
$$;

-- Grava as promoções: [{line, productId, percent | promoPrice, stacking, branchId, start, end, reason}].
-- Alguma linha com erro: nada é gravado e volta a lista dos erros com a linha de cada um.
CREATE FUNCTION app.create_product_promotions(p_name text, p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_row jsonb;
  v_branch uuid;
  v_product uuid;
  v_start date;
  v_end date;
  v_created integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_state text;
  v_constraint text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Lista vazia ou com mais de 500 produtos.';
  END IF;

  BEGIN
    FOR v_row IN SELECT r FROM pg_catalog.jsonb_array_elements(p_rows) r LOOP
      BEGIN
        v_branch := NULLIF(v_row ->> 'branchId', '')::uuid;
        PERFORM app.require_rules_manage(v_branch);
        SELECT p.id INTO v_product FROM public.product p
         WHERE p.id = NULLIF(v_row ->> 'productId', '')::uuid AND p.economic_group_id = v_group AND p.deleted_at IS NULL;
        IF v_product IS NULL THEN
          RAISE EXCEPTION 'Nenhum produto com este código de barras.' USING ERRCODE = 'FA563';
        END IF;
        IF ((v_row ->> 'percent') IS NULL) = ((v_row ->> 'promoPrice') IS NULL) THEN
          RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Percentual ou preço promocional, um dos dois.';
        END IF;
        v_start := app.import_date(v_row ->> 'start', 'inicio');
        v_end := app.import_date(v_row ->> 'end', 'fim');
        IF v_end < v_start THEN
          RAISE EXCEPTION 'A data final é anterior à data inicial.' USING ERRCODE = 'FA565';
        END IF;
        IF (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' <= pg_catalog.now() THEN
          RAISE EXCEPTION 'A promoção já terminou.' USING ERRCODE = 'FA566';
        END IF;
        INSERT INTO public.discount_rule (
          economic_group_id, branch_id, name, kind, level, product_id, percent, promo_price, stacking,
          valid_from, valid_to, reason
        ) VALUES (
          v_group, v_branch, pg_catalog.btrim(COALESCE(p_name, '')), 'promotion', 'product', v_product,
          (v_row ->> 'percent')::numeric, (v_row ->> 'promoPrice')::numeric, v_row ->> 'stacking',
          v_start::timestamp AT TIME ZONE 'America/Sao_Paulo', (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo',
          NULLIF(pg_catalog.btrim(v_row ->> 'reason'), '')
        );
        v_created := v_created + 1;
      EXCEPTION WHEN OTHERS THEN
        GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_constraint = CONSTRAINT_NAME;
        -- Erro que não é de dado (conexão, bloqueio, defeito): para tudo.
        IF v_state !~ '^(FA[0-9]{3}|23[0-9A-Z]{3}|22[0-9A-Z]{3})$' THEN
          RAISE;
        END IF;
        v_errors := v_errors || pg_catalog.jsonb_build_object(
          'line', v_row -> 'line', 'sqlstate', v_state, 'constraint', NULLIF(v_constraint, ''));
      END;
    END LOOP;
    IF pg_catalog.jsonb_array_length(v_errors) > 0 THEN
      -- Tudo ou nada: desfaz as linhas gravadas. Sinal interno, capturado logo abaixo.
      RAISE EXCEPTION SQLSTATE 'ZZPRV';
    END IF;
  EXCEPTION WHEN SQLSTATE 'ZZPRV' THEN
    v_created := 0;
  END;

  RETURN pg_catalog.jsonb_build_object('created', v_created, 'errors', v_errors);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.discount_product(text),
  app.create_product_promotions(text, jsonb)
TO farmaerp_app;
