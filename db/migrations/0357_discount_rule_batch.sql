-- Up Migration
-- Novo desconto em tabela para todos os "Vale para" (retaguarda, Descontos > Novo desconto). A tabela
-- que era só de promoção por produto passa a aceitar os dez tipos de desconto e qualquer alvo
-- (produto, fabricante, agrupamento, grupos de produto ou a loja inteira), uma regra por linha.
-- Continua tudo ou nada, com o erro na linha. O cálculo dos descontos não muda.

DROP FUNCTION app.create_product_promotions(text, jsonb);

-- Grava os descontos: [{line, level, targetId, kind, stacking, branchId, start, end, reason, e os campos do
-- tipo: percent | promoPrice | buyQuantity + payQuantity | minQuantity | paymentMethod | customerGroupId |
-- agreementId | minTotal | coupon}]. Sem level e kind, é promoção de produto. Só a promoção exige o fim.
-- Alguma linha com erro: nada é gravado e volta a lista dos erros com a linha de cada um.
CREATE FUNCTION app.create_discount_rules(p_name text, p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_row jsonb;
  v_level text;
  v_kind text;
  v_branch uuid;
  v_target uuid;
  v_start date;
  v_end date;
  v_created integer := 0;
  v_errors jsonb := '[]'::jsonb;
  v_state text;
  v_constraint text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Lista vazia ou com mais de 500 linhas.';
  END IF;

  BEGIN
    FOR v_row IN SELECT r FROM pg_catalog.jsonb_array_elements(p_rows) r LOOP
      BEGIN
        v_branch := NULLIF(v_row ->> 'branchId', '')::uuid;
        PERFORM app.require_rules_manage(v_branch);
        v_level := COALESCE(v_row ->> 'level', 'product');
        v_kind := COALESCE(v_row ->> 'kind', 'promotion');
        v_target := NULLIF(v_row ->> 'targetId', '')::uuid;
        IF v_level = 'product' AND NOT EXISTS (
             SELECT 1 FROM public.product p
              WHERE p.id = v_target AND p.economic_group_id = v_group AND p.deleted_at IS NULL) THEN
          RAISE EXCEPTION 'Nenhum produto com este código de barras.' USING ERRCODE = 'FA563';
        END IF;
        IF v_kind = 'promotion' AND ((v_row ->> 'percent') IS NULL) = ((v_row ->> 'promoPrice') IS NULL) THEN
          RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Percentual ou preço promocional, um dos dois.';
        END IF;
        v_start := app.import_date(v_row ->> 'start', 'inicio');
        v_end := CASE WHEN NULLIF(v_row ->> 'end', '') IS NOT NULL THEN app.import_date(v_row ->> 'end', 'fim') END;
        IF v_end < v_start THEN
          RAISE EXCEPTION 'A data final é anterior à data inicial.' USING ERRCODE = 'FA565';
        END IF;
        IF (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' <= pg_catalog.now() THEN
          RAISE EXCEPTION 'A promoção já terminou.' USING ERRCODE = 'FA566';
        END IF;
        -- Os campos que não são do tipo ou do alvo a tabela recusa (discount_rule_fields_check e
        -- discount_rule_target_check).
        INSERT INTO public.discount_rule (
          economic_group_id, branch_id, name, kind, level, product_id, product_group_id, manufacturer_id, category_id,
          percent, promo_price, buy_quantity, pay_quantity, min_quantity, payment_method, customer_group_id,
          agreement_id, min_total, coupon, stacking, valid_from, valid_to, reason
        ) VALUES (
          v_group, v_branch, pg_catalog.btrim(COALESCE(p_name, '')), v_kind, v_level,
          CASE WHEN v_level = 'product' THEN v_target END,
          CASE WHEN v_level IN ('price_family', 'pricing_group', 'commission_group') THEN v_target END,
          CASE WHEN v_level = 'manufacturer' THEN v_target END,
          CASE WHEN v_level IN ('subcategory', 'category', 'department') THEN v_target END,
          (v_row ->> 'percent')::numeric, (v_row ->> 'promoPrice')::numeric,
          (v_row ->> 'buyQuantity')::integer, (v_row ->> 'payQuantity')::integer, (v_row ->> 'minQuantity')::integer,
          v_row ->> 'paymentMethod', (v_row ->> 'customerGroupId')::uuid, (v_row ->> 'agreementId')::uuid,
          (v_row ->> 'minTotal')::numeric, NULLIF(pg_catalog.upper(pg_catalog.btrim(v_row ->> 'coupon')), ''),
          v_row ->> 'stacking',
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
GRANT EXECUTE ON FUNCTION app.create_discount_rules(text, jsonb) TO farmaerp_app;
