-- Up Migration

-- IBS/CBS do Catálogo: o grupo passava só com o CST, o cClassTrib e as três alíquotas preenchidos; com
-- uma alíquota em branco (o IBS municipal de 2026 é zero), o grupo ficava de fora sem aviso e o caixa
-- não montava a nota (FA723). Agora vale com o CST e o cClassTrib, alíquota em branco é zero, e as três
-- reduções ficam separadas (o caixa informa o gRed). Sem o CST ou o cClassTrib, Fiscal mostra o motivo
-- (no_reform) para a empresa que informa a reforma na nota.

ALTER TABLE catalog_product_tax
  ADD COLUMN ibs_state_reduction numeric(7, 4) CONSTRAINT catalog_product_tax_ibs_state_reduction_check CHECK (ibs_state_reduction BETWEEN 0 AND 100),
  ADD COLUMN ibs_city_reduction numeric(7, 4) CONSTRAINT catalog_product_tax_ibs_city_reduction_check CHECK (ibs_city_reduction BETWEEN 0 AND 100),
  ADD COLUMN cbs_reduction numeric(7, 4) CONSTRAINT catalog_product_tax_cbs_reduction_check CHECK (cbs_reduction BETWEEN 0 AND 100),
  ADD CONSTRAINT catalog_product_tax_reductions_group_check CHECK (
    num_nonnulls(ibs_state_reduction, ibs_city_reduction, cbs_reduction) = 0 OR ibs_cbs_cst IS NOT NULL
  );

DROP TRIGGER block_immutable_columns ON catalog_product_tax;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON catalog_product_tax
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'catalog_product_id', 'tax_regime', 'state', 'valid_from', 'cfop', 'origin', 'benefit_code', 'icms_cst', 'icms_csosn',
    'icms_rate', 'icms_base_reduction', 'fcp_rate', 'st_base_mode', 'st_mva', 'st_rate', 'st_base_reduction', 'st_fcp_rate',
    'pis_cst', 'pis_rate', 'cofins_cst', 'cofins_rate', 'ibs_cbs_cst', 'class_trib', 'ibs_state_rate', 'ibs_city_rate',
    'cbs_rate', 'ibs_cbs_reduction', 'ibs_state_reduction', 'ibs_city_reduction', 'cbs_reduction'
  );

-- no_reform: a regra do ICMS foi gravada, mas o Catálogo não tem o CST ou o cClassTrib do IBS/CBS.
ALTER TABLE catalog_tax_fetch DROP CONSTRAINT catalog_tax_fetch_status_check;
ALTER TABLE catalog_tax_fetch ADD CONSTRAINT catalog_tax_fetch_status_check
  CHECK (status IN ('ok', 'no_rule', 'incomplete', 'no_reform', 'not_found', 'failed'));

CREATE OR REPLACE FUNCTION app.upsert_catalog_product_taxes(p_item_id uuid, p_taxes jsonb) RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  allowed_keys constant text[] := ARRAY[
    'regimes', 'states', 'validFrom', 'cfop', 'origin', 'benefitCode', 'icmsCst', 'icmsCsosn', 'icmsRate', 'icmsBaseReduction',
    'fcpRate', 'stBaseMode', 'stMva', 'stRate', 'stBaseReduction', 'stFcpRate', 'pisCst', 'pisRate', 'cofinsCst', 'cofinsRate',
    'ibsCbsCst', 'classTrib', 'ibsStateRate', 'ibsCityRate', 'cbsRate', 'ibsCbsReduction',
    'ibsStateReduction', 'ibsCityReduction', 'cbsReduction'
  ];
  entry jsonb;
  unknown_key text;
  regime_value smallint;
  state_value text;
  combination text;
  seen text[] := '{}';
  candidate public.catalog_product_tax;
  current_rule public.catalog_product_tax;
BEGIN
  IF p_taxes IS NULL THEN
    RETURN;
  END IF;
  IF pg_catalog.jsonb_typeof(p_taxes) <> 'array' THEN
    RAISE EXCEPTION 'A tributação do Catálogo tem dados inválidos.'
      USING ERRCODE = 'FA922', DETAIL = 'taxes precisa ser uma lista.';
  END IF;

  FOR entry IN SELECT value FROM pg_catalog.jsonb_array_elements(p_taxes) AS value LOOP
    IF pg_catalog.jsonb_typeof(entry) <> 'object' THEN
      RAISE EXCEPTION 'A tributação do Catálogo tem dados inválidos.'
        USING ERRCODE = 'FA922', DETAIL = 'Cada entrada de taxes precisa ser um objeto.';
    END IF;
    -- Um nome digitado errado não pode virar um imposto vazio.
    SELECT key INTO unknown_key FROM pg_catalog.jsonb_object_keys(entry) AS key WHERE key <> ALL (allowed_keys) LIMIT 1;
    IF FOUND THEN
      RAISE EXCEPTION 'A tributação do Catálogo tem dados inválidos.'
        USING ERRCODE = 'FA922', DETAIL = pg_catalog.format('Campo desconhecido: %s.', unknown_key);
    END IF;
    IF COALESCE(pg_catalog.jsonb_typeof(entry -> 'regimes'), '') <> 'array' OR pg_catalog.jsonb_array_length(entry -> 'regimes') = 0
       OR COALESCE(pg_catalog.jsonb_typeof(entry -> 'states'), '') <> 'array' OR pg_catalog.jsonb_array_length(entry -> 'states') = 0
       OR app.catalog_tax_text(entry, 'validFrom') IS NULL
       OR app.catalog_tax_text(entry, 'cfop') IS NULL
       OR app.catalog_tax_text(entry, 'origin') IS NULL
       OR app.catalog_tax_text(entry, 'pisCst') IS NULL
       OR app.catalog_tax_text(entry, 'cofinsCst') IS NULL THEN
      RAISE EXCEPTION 'A tributação do Catálogo tem dados inválidos.'
        USING ERRCODE = 'FA922', DETAIL = 'Faltam regimes, states, validFrom, cfop, origin, pisCst ou cofinsCst.';
    END IF;

    candidate := NULL;
    candidate.catalog_product_id := p_item_id;
    candidate.valid_from := (entry ->> 'validFrom')::date;
    candidate.cfop := app.catalog_tax_text(entry, 'cfop');
    candidate.origin := (app.catalog_tax_text(entry, 'origin'))::smallint;
    candidate.benefit_code := app.catalog_tax_text(entry, 'benefitCode');
    candidate.icms_cst := app.catalog_tax_text(entry, 'icmsCst');
    candidate.icms_csosn := app.catalog_tax_text(entry, 'icmsCsosn');
    candidate.icms_rate := app.catalog_tax_rate(entry, 'icmsRate');
    candidate.icms_base_reduction := app.catalog_tax_rate(entry, 'icmsBaseReduction');
    candidate.fcp_rate := app.catalog_tax_rate(entry, 'fcpRate');
    candidate.st_base_mode := (app.catalog_tax_text(entry, 'stBaseMode'))::smallint;
    candidate.st_mva := app.catalog_tax_rate(entry, 'stMva');
    candidate.st_rate := app.catalog_tax_rate(entry, 'stRate');
    candidate.st_base_reduction := app.catalog_tax_rate(entry, 'stBaseReduction');
    candidate.st_fcp_rate := app.catalog_tax_rate(entry, 'stFcpRate');
    candidate.pis_cst := app.catalog_tax_text(entry, 'pisCst');
    candidate.pis_rate := app.catalog_tax_rate(entry, 'pisRate');
    candidate.cofins_cst := app.catalog_tax_text(entry, 'cofinsCst');
    candidate.cofins_rate := app.catalog_tax_rate(entry, 'cofinsRate');
    candidate.ibs_cbs_cst := app.catalog_tax_text(entry, 'ibsCbsCst');
    candidate.class_trib := app.catalog_tax_text(entry, 'classTrib');
    candidate.ibs_state_rate := app.catalog_tax_rate(entry, 'ibsStateRate');
    candidate.ibs_city_rate := app.catalog_tax_rate(entry, 'ibsCityRate');
    candidate.cbs_rate := app.catalog_tax_rate(entry, 'cbsRate');
    candidate.ibs_cbs_reduction := app.catalog_tax_rate(entry, 'ibsCbsReduction');
    candidate.ibs_state_reduction := app.catalog_tax_rate(entry, 'ibsStateReduction');
    candidate.ibs_city_reduction := app.catalog_tax_rate(entry, 'ibsCityReduction');
    candidate.cbs_reduction := app.catalog_tax_rate(entry, 'cbsReduction');

    FOR regime_value IN SELECT (value)::smallint FROM pg_catalog.jsonb_array_elements_text(entry -> 'regimes') AS value LOOP
      FOR state_value IN SELECT pg_catalog.upper(pg_catalog.btrim(value)) FROM pg_catalog.jsonb_array_elements_text(entry -> 'states') AS value LOOP
        combination := pg_catalog.format('%s/%s/%s', regime_value, state_value, candidate.valid_from);
        -- Duas entradas para a mesma combinação: valeria a última, sem ninguém perceber.
        IF combination = ANY (seen) THEN
          RAISE EXCEPTION 'A tributação do Catálogo tem dados inválidos.'
            USING ERRCODE = 'FA922', DETAIL = pg_catalog.format('Combinação repetida: %s.', combination);
        END IF;
        seen := seen || combination;

        SELECT * INTO current_rule FROM public.catalog_product_tax t
         WHERE t.catalog_product_id = p_item_id AND t.tax_regime = regime_value AND t.state = state_value
           AND t.valid_from <= candidate.valid_from AND t.deleted_at IS NULL
         ORDER BY t.valid_from DESC
         LIMIT 1;
        IF FOUND THEN
          CONTINUE WHEN (
            current_rule.cfop, current_rule.origin, current_rule.benefit_code, current_rule.icms_cst, current_rule.icms_csosn,
            current_rule.icms_rate, current_rule.icms_base_reduction, current_rule.fcp_rate, current_rule.st_base_mode,
            current_rule.st_mva, current_rule.st_rate, current_rule.st_base_reduction, current_rule.st_fcp_rate,
            current_rule.pis_cst, current_rule.pis_rate, current_rule.cofins_cst, current_rule.cofins_rate,
            current_rule.ibs_cbs_cst, current_rule.class_trib, current_rule.ibs_state_rate, current_rule.ibs_city_rate,
            current_rule.cbs_rate, current_rule.ibs_cbs_reduction, current_rule.ibs_state_reduction,
            current_rule.ibs_city_reduction, current_rule.cbs_reduction
          ) IS NOT DISTINCT FROM (
            candidate.cfop, candidate.origin, candidate.benefit_code, candidate.icms_cst, candidate.icms_csosn,
            candidate.icms_rate, candidate.icms_base_reduction, candidate.fcp_rate, candidate.st_base_mode,
            candidate.st_mva, candidate.st_rate, candidate.st_base_reduction, candidate.st_fcp_rate,
            candidate.pis_cst, candidate.pis_rate, candidate.cofins_cst, candidate.cofins_rate,
            candidate.ibs_cbs_cst, candidate.class_trib, candidate.ibs_state_rate, candidate.ibs_city_rate,
            candidate.cbs_rate, candidate.ibs_cbs_reduction, candidate.ibs_state_reduction,
            candidate.ibs_city_reduction, candidate.cbs_reduction
          );
          IF current_rule.valid_from = candidate.valid_from THEN
            UPDATE public.catalog_product_tax SET deleted_at = pg_catalog.clock_timestamp() WHERE id = current_rule.id;
          END IF;
        END IF;

        INSERT INTO public.catalog_product_tax (
          catalog_product_id, tax_regime, state, valid_from, cfop, origin, benefit_code, icms_cst, icms_csosn, icms_rate,
          icms_base_reduction, fcp_rate, st_base_mode, st_mva, st_rate, st_base_reduction, st_fcp_rate, pis_cst, pis_rate,
          cofins_cst, cofins_rate, ibs_cbs_cst, class_trib, ibs_state_rate, ibs_city_rate, cbs_rate, ibs_cbs_reduction,
          ibs_state_reduction, ibs_city_reduction, cbs_reduction
        ) VALUES (
          p_item_id, regime_value, state_value, candidate.valid_from, candidate.cfop, candidate.origin, candidate.benefit_code,
          candidate.icms_cst, candidate.icms_csosn, candidate.icms_rate, candidate.icms_base_reduction, candidate.fcp_rate,
          candidate.st_base_mode, candidate.st_mva, candidate.st_rate, candidate.st_base_reduction, candidate.st_fcp_rate,
          candidate.pis_cst, candidate.pis_rate, candidate.cofins_cst, candidate.cofins_rate, candidate.ibs_cbs_cst,
          candidate.class_trib, candidate.ibs_state_rate, candidate.ibs_city_rate, candidate.cbs_rate, candidate.ibs_cbs_reduction,
          candidate.ibs_state_reduction, candidate.ibs_city_reduction, candidate.cbs_reduction
        );
      END LOOP;
    END LOOP;
  END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_tax_apply(p_item_id uuid, p_state text, p_branch_id uuid, p_hash text, p_result jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.catalog_product;
  v jsonb := COALESCE(p_result -> 'values', '{}'::jsonb);
  status text := p_result ->> 'status';
  message text := pg_catalog.left(p_result ->> 'message', 500);
  code text := app.clean_digits(v ->> 'cst_icms');
  other text;
  cst text;
  csosn text;
  base jsonb;
  reform jsonb;
  reduction text;
  reform_note text;
BEGIN
  PERFORM app.require_catalog_worker();
  SELECT * INTO item FROM public.catalog_product cp WHERE cp.id = p_item_id AND cp.deleted_at IS NULL;
  IF item.id IS NULL OR status NOT IN ('ok', 'not_found', 'failed') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tributação do Catálogo.';
  END IF;
  IF status = 'ok' THEN
    IF code IS NULL AND app.clean_digits(v ->> 'cfop') IS NULL THEN
      status := 'no_rule';
      message := 'O Catálogo não tem regra de ICMS para o NCM deste item neste estado.';
    ELSIF code IS NULL OR code !~ '^[0-9]{2,3}$' OR app.convert_icms_code(code) IS NULL THEN
      status := 'incomplete';
      message := pg_catalog.format('Código de ICMS do Catálogo fora da tabela: %s.', COALESCE(code, 'vazio'));
    ELSIF COALESCE(app.clean_digits(v ->> 'cfop'), '') !~ '^5[0-9]{3}$' THEN
      status := 'incomplete';
      message := pg_catalog.format('O Catálogo não tem CFOP de venda dentro do estado (veio %s).', COALESCE(v ->> 'cfop', 'vazio'));
    ELSIF app.clean_digits(v ->> 'cst_pis') IS NULL OR app.clean_digits(v ->> 'cst_cofins') IS NULL THEN
      status := 'incomplete';
      message := 'O Catálogo não tem o CST do PIS e do COFINS deste item.';
    ELSIF item.tax_origin IS NULL THEN
      status := 'incomplete';
      message := 'O item não tem a origem (0 a 8) no Catálogo.';
    ELSE
      other := app.convert_icms_code(code);
      cst := CASE WHEN pg_catalog.length(code) = 2 THEN code ELSE other END;
      csosn := CASE WHEN pg_catalog.length(code) = 3 THEN code ELSE other END;
      -- As reduções do IBS e da CBS são uma só aqui: vale quando as do Catálogo são iguais.
      SELECT CASE WHEN pg_catalog.count(DISTINCT r) = 1 THEN pg_catalog.min(r) END INTO reduction
        FROM pg_catalog.unnest(ARRAY[NULLIF(v ->> 'ibs_uf_reduction', ''), NULLIF(v ->> 'ibs_mun_reduction', ''),
                                     NULLIF(v ->> 'cbs_reduction', '')]) AS r WHERE r IS NOT NULL;
      -- IBS/CBS: o grupo vale com o CST e o cClassTrib; alíquota em branco no Catálogo é zero (o IBS
      -- municipal de 2026, por exemplo). Cada redução fica separada (vai no gRed da nota). Sem o CST ou
      -- sem o cClassTrib, a regra do ICMS é gravada e o motivo aparece em Fiscal (no_reform).
      IF app.clean_digits(v ->> 'cst_ibs_cbs') IS NOT NULL AND app.clean_digits(v ->> 'c_class_trib') IS NOT NULL THEN
        reform := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
          'ibsCbsCst', app.clean_digits(v ->> 'cst_ibs_cbs'), 'classTrib', app.clean_digits(v ->> 'c_class_trib'),
          'ibsStateRate', COALESCE(NULLIF(v ->> 'ibs_uf_rate', ''), '0'), 'ibsCityRate', COALESCE(NULLIF(v ->> 'ibs_mun_rate', ''), '0'),
          'cbsRate', COALESCE(NULLIF(v ->> 'cbs_rate', ''), '0'), 'ibsCbsReduction', reduction,
          'ibsStateReduction', NULLIF(v ->> 'ibs_uf_reduction', ''), 'ibsCityReduction', NULLIF(v ->> 'ibs_mun_reduction', ''),
          'cbsReduction', NULLIF(v ->> 'cbs_reduction', '')
        ));
      ELSE
        reform := '{}'::jsonb;
        reform_note := CASE WHEN app.clean_digits(v ->> 'cst_ibs_cbs') IS NULL AND app.clean_digits(v ->> 'c_class_trib') IS NULL
                            THEN 'O Catálogo não tem o CST e o cClassTrib do IBS/CBS deste item.'
                            WHEN app.clean_digits(v ->> 'cst_ibs_cbs') IS NULL THEN 'O Catálogo não tem o CST do IBS/CBS deste item.'
                            ELSE 'O Catálogo não tem o cClassTrib do IBS/CBS deste item.' END;
      END IF;
      base := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'states', pg_catalog.jsonb_build_array(p_state), 'validFrom', app.local_today(),
        'cfop', app.clean_digits(v ->> 'cfop'), 'origin', item.tax_origin,
        'icmsRate', NULLIF(v ->> 'icms_rate', ''), 'icmsBaseReduction', NULLIF(v ->> 'icms_reduction', ''),
        'fcpRate', NULLIF(v ->> 'fcp_rate', ''),
        'stBaseMode', CASE WHEN NULLIF(v ->> 'mva', '') IS NOT NULL THEN 4 END,
        'stMva', NULLIF(v ->> 'mva', ''), 'stRate', NULLIF(v ->> 'icms_st_rate', ''),
        'pisCst', app.clean_digits(v ->> 'cst_pis'), 'pisRate', NULLIF(v ->> 'pis_rate', ''),
        'cofinsCst', app.clean_digits(v ->> 'cst_cofins'), 'cofinsRate', NULLIF(v ->> 'cofins_rate', '')
      )) || reform;
      BEGIN
        PERFORM app.upsert_catalog_product_taxes(item.id, pg_catalog.jsonb_build_array(
          base || pg_catalog.jsonb_build_object('regimes', pg_catalog.jsonb_build_array(2, 3), 'icmsCst', cst),
          base || pg_catalog.jsonb_build_object('regimes', pg_catalog.jsonb_build_array(1, 4), 'icmsCsosn', csosn)
        ));
        message := reform_note;
        IF reform_note IS NOT NULL THEN
          status := 'no_reform';
        END IF;
      EXCEPTION WHEN OTHERS THEN
        status := 'incomplete';
        message := pg_catalog.left('A tributação do Catálogo não fecha com as regras daqui: ' || SQLERRM, 500);
      END;
    END IF;
  END IF;
  INSERT INTO public.catalog_tax_fetch AS f (catalog_product_id, state, branch_id, fetched_at, item_hash, status, source_icms_code, message)
  VALUES (item.id, p_state, p_branch_id, pg_catalog.now(), p_hash, status, CASE WHEN code ~ '^[0-9]{2,3}$' THEN code END, message)
  ON CONFLICT (catalog_product_id, state) WHERE deleted_at IS NULL DO UPDATE
     SET branch_id = EXCLUDED.branch_id, fetched_at = EXCLUDED.fetched_at, item_hash = EXCLUDED.item_hash, status = EXCLUDED.status,
         source_icms_code = EXCLUDED.source_icms_code, message = EXCLUDED.message;
  RETURN status;
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_tax_problems(p_branch_id uuid) RETURNS TABLE (
  product_id uuid, product_code bigint, product_name text, status text, message text, fetched_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id, p.code, p.display_name, f.status, f.message, f.fetched_at
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
    JOIN public.product p ON p.economic_group_id = c.economic_group_id AND p.deleted_at IS NULL
    JOIN public.catalog_tax_fetch f ON f.catalog_product_id = p.catalog_product_id AND f.state = b.state AND f.deleted_at IS NULL
   -- A permissão já é só da filial do grupo do usuário.
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
     AND app.has_permission('fiscal.view', b.id) AND f.status <> 'ok'
     AND (f.status <> 'no_reform' OR c.ibs_cbs_enabled)
   ORDER BY p.display_name, p.id
   LIMIT 200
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
         COUNT(p.id) FILTER (WHERE p.catalog_product_id IS NOT NULL AND NOT EXISTS (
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

-- Busca de novo a tributação de todos os itens vinculados, já na próxima volta (sem esperar o dia).
UPDATE catalog_tax_fetch SET item_hash = NULL WHERE deleted_at IS NULL AND item_hash IS NOT NULL;

-- O painel de tributação do produto mostra as três reduções.
DROP FUNCTION app.resolve_product_tax(uuid, uuid, date);
CREATE FUNCTION app.resolve_product_tax(p_product_id uuid, p_branch_id uuid, p_on date DEFAULT NULL)
RETURNS TABLE (
  status text, tax_regime smallint, state text, tax_id uuid, valid_from date, cfop text, origin smallint, benefit_code text,
  icms_cst text, icms_csosn text, icms_rate numeric, icms_base_reduction numeric, fcp_rate numeric, st_base_mode smallint,
  st_mva numeric, st_rate numeric, st_base_reduction numeric, st_fcp_rate numeric, pis_cst text, pis_rate numeric,
  cofins_cst text, cofins_rate numeric, ibs_cbs_cst text, class_trib text, ibs_state_rate numeric, ibs_city_rate numeric,
  cbs_rate numeric, ibs_cbs_reduction numeric, ibs_state_reduction numeric, ibs_city_reduction numeric, cbs_reduction numeric
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p.catalog_product_id IS NULL THEN 'no_catalog'
              WHEN c.tax_regime IS NULL THEN 'no_regime'
              WHEN b.state IS NULL THEN 'no_state'
              WHEN rule.id IS NULL THEN 'no_rule'
              ELSE 'ok' END,
         c.tax_regime, b.state::text, rule.id, rule.valid_from, rule.cfop, rule.origin, rule.benefit_code,
         rule.icms_cst, rule.icms_csosn, rule.icms_rate, rule.icms_base_reduction, rule.fcp_rate, rule.st_base_mode,
         rule.st_mva, rule.st_rate, rule.st_base_reduction, rule.st_fcp_rate, rule.pis_cst, rule.pis_rate,
         rule.cofins_cst, rule.cofins_rate, rule.ibs_cbs_cst, rule.class_trib, rule.ibs_state_rate, rule.ibs_city_rate,
         rule.cbs_rate, rule.ibs_cbs_reduction, rule.ibs_state_reduction, rule.ibs_city_reduction, rule.cbs_reduction
    FROM public.product p
    JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    JOIN public.branch b ON b.company_id = c.id AND b.id = p_branch_id AND b.deleted_at IS NULL
    LEFT JOIN LATERAL (
      SELECT t.* FROM public.catalog_product_tax t
       WHERE t.catalog_product_id = p.catalog_product_id AND t.tax_regime = c.tax_regime AND t.state = b.state
         AND t.valid_from <= COALESCE(p_on, app.local_today()) AND t.deleted_at IS NULL
       ORDER BY t.valid_from DESC
       LIMIT 1
    ) AS rule ON true
   WHERE p.id = p_product_id AND p.deleted_at IS NULL
$$;
REVOKE ALL ON FUNCTION app.resolve_product_tax(uuid, uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.resolve_product_tax(uuid, uuid, date) TO farmaerp_app;
