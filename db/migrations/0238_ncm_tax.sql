-- Up Migration

-- Tributação pelo NCM (pedido de 08/12): o Catálogo deixou de ter tributação por produto. Agora
-- cada NCM tem uma regra por estado (CEST, CFOP, ICMS, ST, PIS/COFINS, IPI, IBS/CBS e IS) e cada
-- NBS tem os valores dela e as alíquotas por município. A central baixa as duas tabelas uma vez
-- ao dia (/api/v1/ncm e /api/v1/nbs) e relaciona com o NCM (ou a NBS) do cadastro do produto.
-- * O produto guarda o NCM (do Catálogo; sem ele, o próprio) e a origem: a digitada no cadastro
--   vale por cima da do Catálogo; sem nenhuma, a da tributação das notas importadas.
-- * A tributação de um produto numa filial: a regra do NCM no estado da filial, com o código de
--   ICMS do regime da empresa (CST ou CSOSN, convertido pela tabela fixa) e a origem do produto.
--   Sem regra (ou com regra incompleta), vale a tributação própria que veio das notas.
-- * Cópia bloqueada ou desvinculada do Catálogo mantém a tributação que tinha guardada.
-- * Mudança numa regra faz descer de novo, aos caixas das filiais daquele estado, os produtos
--   daquele NCM.
-- A consulta da tributação produto a produto (catalog_tax_fetch, catalog_service_tax) deixa de ser
-- usada; o que foi guardado fica como histórico.

-- ===== Produto: origem e NBS próprias =====

ALTER TABLE product
  -- Origem da mercadoria (0 a 8) digitada no cadastro; vale por cima da do Catálogo.
  ADD COLUMN tax_origin smallint CONSTRAINT product_tax_origin_check CHECK (tax_origin BETWEEN 0 AND 8),
  -- NBS do serviço sem Catálogo.
  ADD COLUMN own_nbs text CONSTRAINT product_own_nbs_check CHECK (own_nbs ~ '^[0-9]{9}$');
CREATE OR REPLACE VIEW v_product WITH (security_invoker = true) AS SELECT * FROM product WHERE deleted_at IS NULL;

CREATE INDEX product_own_ncm_idx ON product (own_ncm) WHERE deleted_at IS NULL AND own_ncm IS NOT NULL;
CREATE INDEX catalog_product_ncm_idx ON catalog_product (ncm) WHERE deleted_at IS NULL AND ncm IS NOT NULL;

-- ===== Tabelas baixadas do Catálogo (as mesmas para todos os clientes) =====

CREATE TABLE fiscal_ncm (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  code text NOT NULL CONSTRAINT fiscal_ncm_code_check CHECK (code ~ '^[0-9]{8}$'),
  description text NOT NULL CONSTRAINT fiscal_ncm_description_check CHECK (length(description) <= 500),
  notes text CONSTRAINT fiscal_ncm_notes_check CHECK (length(notes) <= 2000),
  -- NCM que saiu da tabela do Catálogo fica inativo (e as regras dele são excluídas).
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX fiscal_ncm_code_key ON fiscal_ncm (code) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_ncm');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_ncm
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('code');
CREATE POLICY fiscal_ncm_select ON fiscal_ncm FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_fiscal_ncm WITH (security_invoker = true) AS SELECT * FROM fiscal_ncm WHERE deleted_at IS NULL;
GRANT SELECT ON fiscal_ncm, v_fiscal_ncm TO farmaerp_app;

-- Regra de um NCM num estado, já no formato daqui. O código de ICMS do Catálogo vem num campo só
-- (CST ou CSOSN): os dois são guardados, um deles convertido pela tabela fixa.
CREATE TABLE fiscal_ncm_rule (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  ncm_id uuid NOT NULL REFERENCES fiscal_ncm (id),
  state char(2) NOT NULL CONSTRAINT fiscal_ncm_rule_state_check CHECK (state IN (
    'AC', 'AL', 'AM', 'AP', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MG', 'MS', 'MT', 'PA', 'PB', 'PE', 'PI',
    'PR', 'RJ', 'RN', 'RO', 'RR', 'RS', 'SC', 'SE', 'SP', 'TO'
  )),
  -- Resumo dos valores do Catálogo: só regra que mudou é gravada de novo.
  source_hash text NOT NULL CONSTRAINT fiscal_ncm_rule_source_hash_check CHECK (source_hash ~ '^[0-9a-f]{32}$'),
  -- Os valores como vieram (para a tela e para conferir).
  source_values jsonb NOT NULL,
  -- ok: vale para as notas; incomplete: falta CFOP de venda, código de ICMS ou CST do PIS/COFINS.
  status text NOT NULL CONSTRAINT fiscal_ncm_rule_status_check CHECK (status IN ('ok', 'incomplete')),
  message text CONSTRAINT fiscal_ncm_rule_message_check CHECK (length(message) <= 500),
  cest text CONSTRAINT fiscal_ncm_rule_cest_check CHECK (cest ~ '^[0-9]{7}$'),
  cfop text CONSTRAINT fiscal_ncm_rule_cfop_check CHECK (cfop ~ '^[0-9]{4}$'),
  icms_cst text CONSTRAINT fiscal_ncm_rule_icms_cst_check CHECK (
    icms_cst IN ('00', '10', '20', '30', '40', '41', '50', '51', '60', '70', '90')
  ),
  icms_csosn text CONSTRAINT fiscal_ncm_rule_icms_csosn_check CHECK (
    icms_csosn IN ('101', '102', '103', '201', '202', '203', '300', '400', '500', '900')
  ),
  icms_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_icms_rate_check CHECK (icms_rate BETWEEN 0 AND 100),
  icms_base_reduction numeric(7, 4) CONSTRAINT fiscal_ncm_rule_icms_base_reduction_check CHECK (icms_base_reduction BETWEEN 0 AND 100),
  fcp_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_fcp_rate_check CHECK (fcp_rate BETWEEN 0 AND 100),
  st_mva numeric(9, 4) CONSTRAINT fiscal_ncm_rule_st_mva_check CHECK (st_mva BETWEEN 0 AND 1000),
  st_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_st_rate_check CHECK (st_rate BETWEEN 0 AND 100),
  pis_cst text CONSTRAINT fiscal_ncm_rule_pis_cst_check CHECK (pis_cst ~ '^[0-9]{2}$'),
  pis_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_pis_rate_check CHECK (pis_rate BETWEEN 0 AND 100),
  cofins_cst text CONSTRAINT fiscal_ncm_rule_cofins_cst_check CHECK (cofins_cst ~ '^[0-9]{2}$'),
  cofins_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_cofins_rate_check CHECK (cofins_rate BETWEEN 0 AND 100),
  -- IBS/CBS: só com o CST e o cClassTrib; alíquota em branco é zero, cada redução separada (gRed).
  ibs_cbs_cst text CONSTRAINT fiscal_ncm_rule_ibs_cbs_cst_check CHECK (ibs_cbs_cst ~ '^[0-9]{3}$'),
  class_trib text CONSTRAINT fiscal_ncm_rule_class_trib_check CHECK (class_trib ~ '^[0-9]{6}$'),
  ibs_state_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_ibs_state_rate_check CHECK (ibs_state_rate BETWEEN 0 AND 100),
  ibs_city_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_ibs_city_rate_check CHECK (ibs_city_rate BETWEEN 0 AND 100),
  cbs_rate numeric(7, 4) CONSTRAINT fiscal_ncm_rule_cbs_rate_check CHECK (cbs_rate BETWEEN 0 AND 100),
  ibs_state_reduction numeric(7, 4) CONSTRAINT fiscal_ncm_rule_ibs_state_reduction_check CHECK (ibs_state_reduction BETWEEN 0 AND 100),
  ibs_city_reduction numeric(7, 4) CONSTRAINT fiscal_ncm_rule_ibs_city_reduction_check CHECK (ibs_city_reduction BETWEEN 0 AND 100),
  cbs_reduction numeric(7, 4) CONSTRAINT fiscal_ncm_rule_cbs_reduction_check CHECK (cbs_reduction BETWEEN 0 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT fiscal_ncm_rule_ok_check CHECK (
    status <> 'ok' OR (cfop IS NOT NULL AND icms_cst IS NOT NULL AND icms_csosn IS NOT NULL AND pis_cst IS NOT NULL AND cofins_cst IS NOT NULL)
  )
);
CREATE UNIQUE INDEX fiscal_ncm_rule_key ON fiscal_ncm_rule (ncm_id, state) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_ncm_rule');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_ncm_rule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('ncm_id', 'state');
CREATE POLICY fiscal_ncm_rule_select ON fiscal_ncm_rule FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_fiscal_ncm_rule WITH (security_invoker = true) AS SELECT * FROM fiscal_ncm_rule WHERE deleted_at IS NULL;
GRANT SELECT ON fiscal_ncm_rule, v_fiscal_ncm_rule TO farmaerp_app;

-- NBS com os valores dela e as alíquotas por município (município vazio = todos), como vieram.
CREATE TABLE fiscal_nbs (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  code text NOT NULL CONSTRAINT fiscal_nbs_code_check CHECK (code ~ '^[0-9]{9}$'),
  description text NOT NULL CONSTRAINT fiscal_nbs_description_check CHECK (length(description) <= 500),
  notes text CONSTRAINT fiscal_nbs_notes_check CHECK (length(notes) <= 2000),
  active boolean NOT NULL DEFAULT true,
  source_hash text NOT NULL CONSTRAINT fiscal_nbs_source_hash_check CHECK (source_hash ~ '^[0-9a-f]{32}$'),
  source_values jsonb NOT NULL,
  municipalities jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT fiscal_nbs_municipalities_check CHECK (jsonb_typeof(municipalities) = 'array'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX fiscal_nbs_code_key ON fiscal_nbs (code) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_nbs');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_nbs
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('code');
CREATE POLICY fiscal_nbs_select ON fiscal_nbs FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_fiscal_nbs WITH (security_invoker = true) AS SELECT * FROM fiscal_nbs WHERE deleted_at IS NULL;
GRANT SELECT ON fiscal_nbs, v_fiscal_nbs TO farmaerp_app;

-- Situação de cada download (NCM e NBS): uma linha por tabela.
CREATE TABLE fiscal_table_download (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  kind text NOT NULL CONSTRAINT fiscal_table_download_kind_check CHECK (kind IN ('ncm', 'nbs')),
  status text NOT NULL CONSTRAINT fiscal_table_download_status_check CHECK (status IN ('running', 'ok', 'failed')),
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  -- Último download completo: a rotina diária só baixa de novo 20 horas depois.
  last_ok_at timestamptz,
  total integer CONSTRAINT fiscal_table_download_total_check CHECK (total >= 0),
  changed integer CONSTRAINT fiscal_table_download_changed_check CHECK (changed >= 0),
  message text CONSTRAINT fiscal_table_download_message_check CHECK (length(message) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX fiscal_table_download_kind_key ON fiscal_table_download (kind) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_table_download');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_table_download
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('kind');
CREATE POLICY fiscal_table_download_select ON fiscal_table_download FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_fiscal_table_download WITH (security_invoker = true) AS SELECT * FROM fiscal_table_download WHERE deleted_at IS NULL;
GRANT SELECT ON fiscal_table_download, v_fiscal_table_download TO farmaerp_app;

-- ===== Leitura dos valores do Catálogo =====

-- Número do Catálogo (texto, vírgula ou ponto). Vazio ou inválido: nulo.
CREATE FUNCTION app.fiscal_number(p_values jsonb, p_key text, p_max numeric DEFAULT 100) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN x.v ~ '^[0-9]+(\.[0-9]+)?$' AND x.v::numeric <= p_max THEN pg_catalog.round(x.v::numeric, 4) END
    FROM (SELECT pg_catalog.replace(pg_catalog.btrim(COALESCE(p_values ->> p_key, '')), ',', '.') AS v) AS x
$$;

-- Campo preenchido no Catálogo que não pôde ser lido.
CREATE FUNCTION app.fiscal_number_bad(p_values jsonb, p_key text, p_max numeric DEFAULT 100) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.btrim(COALESCE(p_values ->> p_key, '')) <> '' AND app.fiscal_number(p_values, p_key, p_max) IS NULL
$$;

-- Converte os valores de um NCM num estado (como o Catálogo manda) para a regra daqui.
CREATE FUNCTION app.fiscal_ncm_rule_parse(p_values jsonb) RETURNS public.fiscal_ncm_rule
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  r public.fiscal_ncm_rule;
  code text := app.clean_digits(p_values ->> 'cst_icms');
  bad text[];
  digits text;
BEGIN
  r.source_values := p_values;
  digits := app.clean_digits(p_values ->> 'cest');
  r.cest := CASE WHEN digits ~ '^[0-9]{7}$' THEN digits END;
  digits := app.clean_digits(p_values ->> 'cfop');
  r.cfop := CASE WHEN digits ~ '^[0-9]{4}$' THEN digits END;
  IF code ~ '^[0-9]{2,3}$' AND app.convert_icms_code(code) IS NOT NULL THEN
    r.icms_cst := CASE WHEN pg_catalog.length(code) = 2 THEN code ELSE app.convert_icms_code(code) END;
    r.icms_csosn := CASE WHEN pg_catalog.length(code) = 3 THEN code ELSE app.convert_icms_code(code) END;
  END IF;
  r.icms_rate := app.fiscal_number(p_values, 'icms_rate');
  r.icms_base_reduction := app.fiscal_number(p_values, 'icms_reduction');
  r.fcp_rate := app.fiscal_number(p_values, 'fcp_rate');
  r.st_mva := app.fiscal_number(p_values, 'mva', 1000);
  r.st_rate := app.fiscal_number(p_values, 'icms_st_rate');
  digits := app.clean_digits(p_values ->> 'cst_pis');
  r.pis_cst := CASE WHEN digits ~ '^[0-9]{2}$' THEN digits END;
  r.pis_rate := app.fiscal_number(p_values, 'pis_rate');
  digits := app.clean_digits(p_values ->> 'cst_cofins');
  r.cofins_cst := CASE WHEN digits ~ '^[0-9]{2}$' THEN digits END;
  r.cofins_rate := app.fiscal_number(p_values, 'cofins_rate');
  -- IBS/CBS vale com o CST e o cClassTrib (alíquota em branco é zero, como o IBS municipal de 2026).
  IF app.clean_digits(p_values ->> 'cst_ibs_cbs') ~ '^[0-9]{3}$' AND app.clean_digits(p_values ->> 'c_class_trib') ~ '^[0-9]{6}$' THEN
    r.ibs_cbs_cst := app.clean_digits(p_values ->> 'cst_ibs_cbs');
    r.class_trib := app.clean_digits(p_values ->> 'c_class_trib');
    r.ibs_state_rate := COALESCE(app.fiscal_number(p_values, 'ibs_uf_rate'), 0);
    r.ibs_city_rate := COALESCE(app.fiscal_number(p_values, 'ibs_mun_rate'), 0);
    r.cbs_rate := COALESCE(app.fiscal_number(p_values, 'cbs_rate'), 0);
    r.ibs_state_reduction := app.fiscal_number(p_values, 'ibs_uf_reduction');
    r.ibs_city_reduction := app.fiscal_number(p_values, 'ibs_mun_reduction');
    r.cbs_reduction := app.fiscal_number(p_values, 'cbs_reduction');
  END IF;
  SELECT pg_catalog.array_agg(k.label ORDER BY k.n) INTO bad
    FROM (VALUES (1, 'icms_rate', 'alíquota de ICMS', 100), (2, 'icms_reduction', 'redução do ICMS', 100),
                 (3, 'fcp_rate', 'FCP', 100), (4, 'mva', 'MVA', 1000), (5, 'icms_st_rate', 'alíquota do ICMS-ST', 100),
                 (6, 'pis_rate', 'alíquota do PIS', 100), (7, 'cofins_rate', 'alíquota da COFINS', 100),
                 (8, 'ibs_uf_rate', 'IBS estadual', 100), (9, 'ibs_mun_rate', 'IBS municipal', 100), (10, 'cbs_rate', 'CBS', 100),
                 (11, 'ibs_uf_reduction', 'redução do IBS estadual', 100), (12, 'ibs_mun_reduction', 'redução do IBS municipal', 100),
                 (13, 'cbs_reduction', 'redução da CBS', 100)) AS k (n, key, label, max)
   WHERE app.fiscal_number_bad(p_values, k.key, k.max);
  r.status := 'incomplete';
  IF r.cfop IS NULL OR r.cfop !~ '^5[0-9]{3}$' THEN
    r.message := pg_catalog.format('Sem CFOP de venda dentro do estado (veio %s).',
                                   COALESCE(NULLIF(pg_catalog.btrim(p_values ->> 'cfop'), ''), 'vazio'));
  ELSIF r.icms_cst IS NULL THEN
    r.message := pg_catalog.format('Código de ICMS fora da tabela (veio %s).', COALESCE(code, 'vazio'));
  ELSIF r.pis_cst IS NULL OR r.cofins_cst IS NULL THEN
    r.message := 'Sem o CST do PIS e da COFINS.';
  ELSIF bad IS NOT NULL THEN
    r.message := pg_catalog.left('Valores inválidos: ' || pg_catalog.array_to_string(bad, ', ') || '.', 500);
  ELSE
    r.status := 'ok';
  END IF;
  RETURN r;
END;
$$;

-- Regra no formato que o caixa e as notas usam (o mesmo da tributação guardada antes).
CREATE FUNCTION app.fiscal_ncm_rule_entry(p_rule public.fiscal_ncm_rule, p_regime smallint, p_origin smallint) RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_rule.id,
    -- Sem vigência no Catálogo: a regra vale desde sempre.
    'valid_from', '2000-01-01',
    'cfop', p_rule.cfop, 'origin', p_origin, 'benefit_code', NULL,
    'icms_cst', CASE WHEN p_regime IN (2, 3) THEN p_rule.icms_cst END,
    'icms_csosn', CASE WHEN p_regime IN (1, 4) THEN p_rule.icms_csosn END,
    'icms_rate', p_rule.icms_rate, 'icms_base_reduction', p_rule.icms_base_reduction, 'fcp_rate', p_rule.fcp_rate,
    'st_base_mode', CASE WHEN p_rule.st_mva IS NOT NULL THEN 4 END, 'st_mva', p_rule.st_mva, 'st_rate', p_rule.st_rate,
    'st_base_reduction', NULL, 'st_fcp_rate', NULL,
    'pis_cst', p_rule.pis_cst, 'pis_rate', p_rule.pis_rate, 'cofins_cst', p_rule.cofins_cst, 'cofins_rate', p_rule.cofins_rate,
    'ibs_cbs_cst', p_rule.ibs_cbs_cst, 'class_trib', p_rule.class_trib, 'ibs_state_rate', p_rule.ibs_state_rate,
    'ibs_city_rate', p_rule.ibs_city_rate, 'cbs_rate', p_rule.cbs_rate,
    -- Redução comum só quando as três são iguais (o caixa usa a de cada uma quando existe).
    'ibs_cbs_reduction', CASE WHEN p_rule.ibs_state_reduction = p_rule.ibs_city_reduction
                               AND p_rule.ibs_city_reduction = p_rule.cbs_reduction THEN p_rule.cbs_reduction END,
    'ibs_state_reduction', p_rule.ibs_state_reduction, 'ibs_city_reduction', p_rule.ibs_city_reduction,
    'cbs_reduction', p_rule.cbs_reduction
  )
$$;

-- ===== Download (rotina do Catálogo) =====

-- Começa o download de uma tabela. A rotina de hora em hora só baixa de novo 20 horas depois do
-- último completo; o botão baixa na hora. Um download parado há mais de 30 minutos é retomado.
CREATE FUNCTION app.fiscal_download_start(p_kind text, p_trigger text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  row public.fiscal_table_download;
BEGIN
  PERFORM app.require_catalog_worker();
  IF p_kind NOT IN ('ncm', 'nbs') OR p_trigger NOT IN ('schedule', 'manual') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Download das tabelas fiscais.';
  END IF;
  INSERT INTO public.fiscal_table_download (kind, status, started_at, finished_at)
  VALUES (p_kind, 'failed', pg_catalog.now(), pg_catalog.now())
  ON CONFLICT (kind) WHERE deleted_at IS NULL DO NOTHING;
  SELECT * INTO row FROM public.fiscal_table_download d WHERE d.kind = p_kind AND d.deleted_at IS NULL FOR UPDATE;
  IF row.status = 'running' AND row.started_at > pg_catalog.now() - interval '30 minutes' THEN
    RETURN false;
  END IF;
  IF p_trigger = 'schedule' AND row.last_ok_at > pg_catalog.now() - interval '20 hours' THEN
    RETURN false;
  END IF;
  UPDATE public.fiscal_table_download SET status = 'running', started_at = pg_catalog.now(), finished_at = NULL, message = NULL
   WHERE id = row.id;
  RETURN true;
END;
$$;

-- Produtos de NCMs que mudaram em certos estados descem de novo aos caixas das filiais daquele
-- estado. p_pairs: 'NCM:UF'.
CREATE FUNCTION app.fiscal_ncm_mark_products(p_pairs text[]) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target record;
BEGIN
  FOR target IN
    WITH pairs AS (
      SELECT DISTINCT pg_catalog.split_part(x, ':', 1) AS ncm, pg_catalog.split_part(x, ':', 2) AS state
        FROM pg_catalog.unnest(p_pairs) AS x
    ), products AS (
      SELECT p.id, p.economic_group_id, cp.ncm
        FROM public.catalog_product cp
        JOIN public.product p ON p.catalog_product_id = cp.id AND p.deleted_at IS NULL
       WHERE cp.ncm IN (SELECT pairs.ncm FROM pairs) AND cp.deleted_at IS NULL
      UNION
      SELECT p.id, p.economic_group_id, p.own_ncm
        FROM public.product p
        LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
       WHERE p.own_ncm IN (SELECT pairs.ncm FROM pairs) AND p.deleted_at IS NULL AND cp.ncm IS NULL
    )
    SELECT DISTINCT pr.id, pr.economic_group_id, b.id AS branch_id
      FROM products pr
      JOIN pairs ON pairs.ncm = pr.ncm
      JOIN public.company c ON c.economic_group_id = pr.economic_group_id AND c.deleted_at IS NULL
      JOIN public.branch b ON b.company_id = c.id AND b.state = pairs.state AND b.deleted_at IS NULL
  LOOP
    PERFORM app.mark_sync_change('product', target.id, target.economic_group_id, target.branch_id);
  END LOOP;
END;
$$;

-- Grava uma parte da tabela de NCM (como o Catálogo manda em /api/v1/ncm). Só regra que mudou é
-- gravada; estado que saiu do NCM tem a regra excluída. Devolve quantas regras mudaram.
CREATE FUNCTION app.fiscal_ncm_apply(p_items jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  v_code text;
  v_ncm_id uuid;
  v_uf text;
  v_values jsonb;
  v_hash text;
  pairs text[] := '{}';
  removed text[];
BEGIN
  PERFORM app.require_catalog_worker();
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tabela de NCM.';
  END IF;
  FOR item IN SELECT x FROM pg_catalog.jsonb_array_elements(p_items) AS x LOOP
    v_code := app.clean_digits(item ->> 'code');
    CONTINUE WHEN v_code IS NULL OR v_code !~ '^[0-9]{8}$';
    INSERT INTO public.fiscal_ncm AS n (code, description, notes, active)
    VALUES (v_code, pg_catalog.left(COALESCE(pg_catalog.btrim(item ->> 'description'), ''), 500),
            NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(item ->> 'notes', '')), 2000), ''), true)
    ON CONFLICT (code) WHERE deleted_at IS NULL DO UPDATE
       SET description = EXCLUDED.description, notes = EXCLUDED.notes, active = true
     WHERE (n.description, n.notes, n.active) IS DISTINCT FROM (EXCLUDED.description, EXCLUDED.notes, true);
    SELECT n.id INTO v_ncm_id FROM public.fiscal_ncm n WHERE n.code = v_code AND n.deleted_at IS NULL;
    FOR v_uf, v_values IN SELECT s.key, s.value FROM pg_catalog.jsonb_each(
                   CASE WHEN pg_catalog.jsonb_typeof(item -> 'states') = 'object' THEN item -> 'states' ELSE '{}'::jsonb END) AS s LOOP
      CONTINUE WHEN v_uf NOT IN ('AC', 'AL', 'AM', 'AP', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MG', 'MS', 'MT', 'PA', 'PB', 'PE', 'PI',
                               'PR', 'RJ', 'RN', 'RO', 'RR', 'RS', 'SC', 'SE', 'SP', 'TO')
                    OR pg_catalog.jsonb_typeof(v_values) <> 'object';
      v_values := v_values - 'updated_at';
      v_hash := pg_catalog.md5(v_values::text);
      CONTINUE WHEN EXISTS (SELECT 1 FROM public.fiscal_ncm_rule r
                             WHERE r.ncm_id = v_ncm_id AND r.state = v_uf AND r.deleted_at IS NULL AND r.source_hash = v_hash);
      INSERT INTO public.fiscal_ncm_rule AS r (
        ncm_id, state, source_hash, source_values, status, message, cest, cfop, icms_cst, icms_csosn, icms_rate,
        icms_base_reduction, fcp_rate, st_mva, st_rate, pis_cst, pis_rate, cofins_cst, cofins_rate, ibs_cbs_cst, class_trib,
        ibs_state_rate, ibs_city_rate, cbs_rate, ibs_state_reduction, ibs_city_reduction, cbs_reduction
      )
      SELECT v_ncm_id, v_uf, v_hash, v_values, x.status, x.message, x.cest, x.cfop, x.icms_cst, x.icms_csosn, x.icms_rate,
             x.icms_base_reduction, x.fcp_rate, x.st_mva, x.st_rate, x.pis_cst, x.pis_rate, x.cofins_cst, x.cofins_rate,
             x.ibs_cbs_cst, x.class_trib, x.ibs_state_rate, x.ibs_city_rate, x.cbs_rate, x.ibs_state_reduction,
             x.ibs_city_reduction, x.cbs_reduction
        FROM app.fiscal_ncm_rule_parse(v_values) AS x
      ON CONFLICT (ncm_id, state) WHERE deleted_at IS NULL DO UPDATE
         SET source_hash = EXCLUDED.source_hash, source_values = EXCLUDED.source_values, status = EXCLUDED.status,
             message = EXCLUDED.message, cest = EXCLUDED.cest, cfop = EXCLUDED.cfop, icms_cst = EXCLUDED.icms_cst,
             icms_csosn = EXCLUDED.icms_csosn, icms_rate = EXCLUDED.icms_rate, icms_base_reduction = EXCLUDED.icms_base_reduction,
             fcp_rate = EXCLUDED.fcp_rate, st_mva = EXCLUDED.st_mva, st_rate = EXCLUDED.st_rate, pis_cst = EXCLUDED.pis_cst,
             pis_rate = EXCLUDED.pis_rate, cofins_cst = EXCLUDED.cofins_cst, cofins_rate = EXCLUDED.cofins_rate,
             ibs_cbs_cst = EXCLUDED.ibs_cbs_cst, class_trib = EXCLUDED.class_trib, ibs_state_rate = EXCLUDED.ibs_state_rate,
             ibs_city_rate = EXCLUDED.ibs_city_rate, cbs_rate = EXCLUDED.cbs_rate,
             ibs_state_reduction = EXCLUDED.ibs_state_reduction, ibs_city_reduction = EXCLUDED.ibs_city_reduction,
             cbs_reduction = EXCLUDED.cbs_reduction;
      pairs := pairs || (v_code || ':' || v_uf);
    END LOOP;
    -- Estado que não veio mais no NCM: a regra sai.
    WITH gone AS (
      UPDATE public.fiscal_ncm_rule r SET deleted_at = pg_catalog.now()
       WHERE r.ncm_id = v_ncm_id AND r.deleted_at IS NULL
         AND NOT (CASE WHEN pg_catalog.jsonb_typeof(item -> 'states') = 'object' THEN item -> 'states' ELSE '{}'::jsonb END ? r.state)
      RETURNING r.state
    )
    SELECT pg_catalog.array_agg(v_code || ':' || g.state) INTO removed FROM gone g;
    pairs := pairs || COALESCE(removed, '{}');
  END LOOP;
  IF pg_catalog.cardinality(pairs) > 0 THEN
    PERFORM app.fiscal_ncm_mark_products(pairs);
  END IF;
  RETURN pg_catalog.cardinality(pairs);
END;
$$;

-- Grava uma parte da tabela de NBS (como o Catálogo manda em /api/v1/nbs). Devolve quantas mudaram.
CREATE FUNCTION app.fiscal_nbs_apply(p_items jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  v_code text;
  base jsonb;
  cities jsonb;
  h text;
  changed integer := 0;
BEGIN
  PERFORM app.require_catalog_worker();
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tabela de NBS.';
  END IF;
  FOR item IN SELECT x FROM pg_catalog.jsonb_array_elements(p_items) AS x LOOP
    v_code := app.clean_digits(item ->> 'code');
    CONTINUE WHEN v_code IS NULL OR v_code !~ '^[0-9]{9}$';
    base := item - ARRAY['code', 'description', 'notes', 'updated_at', 'municipalities', 'active'];
    -- Município pelo código IBGE (vazio = todos os municípios), só com os valores por município.
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'city_code', CASE WHEN app.clean_digits(m ->> 'ibge') ~ '^[0-9]{7}$' THEN app.clean_digits(m ->> 'ibge') END,
             'iss_rate', m ->> 'iss_rate', 'ibs_mun_rate', m ->> 'ibs_mun_rate', 'ibs_mun_reduction', m ->> 'ibs_mun_reduction')
             ORDER BY app.clean_digits(m ->> 'ibge') NULLS FIRST), '[]'::jsonb)
      INTO cities
      FROM pg_catalog.jsonb_array_elements(
             CASE WHEN pg_catalog.jsonb_typeof(item -> 'municipalities') = 'array' THEN item -> 'municipalities' ELSE '[]'::jsonb END) AS m
     WHERE pg_catalog.jsonb_typeof(m) = 'object';
    h := pg_catalog.md5(pg_catalog.jsonb_build_array(item ->> 'description', item ->> 'notes', base, cities)::text);
    CONTINUE WHEN EXISTS (SELECT 1 FROM public.fiscal_nbs n WHERE n.code = v_code AND n.deleted_at IS NULL
                                                               AND n.source_hash = h AND n.active);
    INSERT INTO public.fiscal_nbs AS n (code, description, notes, active, source_hash, source_values, municipalities)
    VALUES (v_code, pg_catalog.left(COALESCE(pg_catalog.btrim(item ->> 'description'), ''), 500),
            NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(item ->> 'notes', '')), 2000), ''), true, h, base, cities)
    ON CONFLICT (code) WHERE deleted_at IS NULL DO UPDATE
       SET description = EXCLUDED.description, notes = EXCLUDED.notes, active = true, source_hash = EXCLUDED.source_hash,
           source_values = EXCLUDED.source_values, municipalities = EXCLUDED.municipalities;
    changed := changed + 1;
  END LOOP;
  RETURN changed;
END;
$$;

-- Fim do download. Completo (ok): o que não veio na tabela fica inativo (o NCM perde as regras).
CREATE FUNCTION app.fiscal_download_finish(p_kind text, p_status text, p_total integer, p_changed integer, p_message text, p_seen text[])
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pairs text[];
  gone integer := 0;
BEGIN
  PERFORM app.require_catalog_worker();
  IF p_kind NOT IN ('ncm', 'nbs') OR p_status NOT IN ('ok', 'failed') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Download das tabelas fiscais.';
  END IF;
  IF p_status = 'ok' AND p_seen IS NOT NULL AND p_kind = 'ncm' THEN
    WITH old AS (
      UPDATE public.fiscal_ncm n SET active = false
       WHERE n.deleted_at IS NULL AND n.active AND NOT (n.code = ANY (p_seen))
      RETURNING n.id, n.code
    ), rules AS (
      UPDATE public.fiscal_ncm_rule r SET deleted_at = pg_catalog.now()
        FROM old WHERE r.ncm_id = old.id AND r.deleted_at IS NULL
      RETURNING old.code || ':' || r.state AS pair
    )
    SELECT pg_catalog.array_agg(pair) INTO pairs FROM rules;
    gone := COALESCE(pg_catalog.cardinality(pairs), 0);
    IF gone > 0 THEN
      PERFORM app.fiscal_ncm_mark_products(pairs);
    END IF;
  ELSIF p_status = 'ok' AND p_seen IS NOT NULL THEN
    UPDATE public.fiscal_nbs n SET active = false WHERE n.deleted_at IS NULL AND n.active AND NOT (n.code = ANY (p_seen));
    GET DIAGNOSTICS gone = ROW_COUNT;
  END IF;
  UPDATE public.fiscal_table_download d
     SET status = p_status, finished_at = pg_catalog.now(),
         last_ok_at = CASE WHEN p_status = 'ok' THEN pg_catalog.now() ELSE d.last_ok_at END,
         total = CASE WHEN p_status = 'ok' THEN GREATEST(p_total, 0) ELSE d.total END,
         changed = CASE WHEN p_status = 'ok' THEN GREATEST(COALESCE(p_changed, 0) + gone, 0) ELSE d.changed END,
         message = pg_catalog.left(p_message, 500)
   WHERE d.kind = p_kind AND d.deleted_at IS NULL;
END;
$$;

REVOKE ALL ON FUNCTION app.fiscal_number(jsonb, text, numeric), app.fiscal_number_bad(jsonb, text, numeric),
  app.fiscal_ncm_rule_parse(jsonb), app.fiscal_ncm_rule_entry(public.fiscal_ncm_rule, smallint, smallint),
  app.fiscal_download_start(text, text), app.fiscal_ncm_mark_products(text[]), app.fiscal_ncm_apply(jsonb),
  app.fiscal_nbs_apply(jsonb), app.fiscal_download_finish(text, text, integer, integer, text, text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.fiscal_download_start(text, text), app.fiscal_ncm_apply(jsonb), app.fiscal_nbs_apply(jsonb),
  app.fiscal_download_finish(text, text, integer, integer, text, text[]) TO farmaerp_app;

-- ===== Tributação do produto numa filial =====

-- A tributação que vale para o produto na filial e o motivo quando a do NCM não vale:
-- {source: 'ncm' | 'copy' | 'own' | null, reason, message, ncm, cest, entry: regra no formato do caixa}.
-- Motivos: no_regime, no_state, no_ncm, ncm_unknown, no_rule, incomplete, no_origin e no_reform
-- (a regra vale, mas sem IBS/CBS, numa empresa que já emite o IBS/CBS).
CREATE FUNCTION app.product_tax_entry(p_product_id uuid, p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  p public.product;
  cp public.catalog_product;
  v_regime smallint;
  ibs_enabled boolean;
  v_state text;
  v_ncm text;
  v_origin smallint;
  rule public.fiscal_ncm_rule;
  known boolean;
  legacy public.catalog_product_tax;
  own public.product_tax_rule;
  v_reason text;
  v_message text;
  v_cest text;
BEGIN
  SELECT * INTO p FROM public.product x WHERE x.id = p_product_id AND x.deleted_at IS NULL;
  IF p.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO cp FROM public.catalog_product x WHERE x.id = p.catalog_product_id;
  SELECT c.tax_regime, c.ibs_cbs_enabled, b.state::text INTO v_regime, ibs_enabled, v_state
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND c.economic_group_id = p.economic_group_id;
  v_ncm := COALESCE(cp.ncm, p.own_ncm);
  v_cest := COALESCE(cp.cest, p.own_cest);
  IF v_regime IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('source', NULL, 'reason', 'no_regime', 'ncm', v_ncm, 'cest', v_cest,
      'message', 'A empresa não tem o regime tributário: informe em Fiscal.');
  END IF;
  IF v_state IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('source', NULL, 'reason', 'no_state', 'ncm', v_ncm, 'cest', v_cest,
      'message', 'A filial não tem o estado: informe em Empresas e filiais.');
  END IF;
  -- Origem do produto: a digitada vale por cima da do Catálogo.
  v_origin := COALESCE(p.tax_origin, cp.tax_origin);
  SELECT * INTO own FROM public.product_tax_rule r
   WHERE r.product_id = p.id AND r.tax_regime = v_regime AND r.state = v_state AND r.deleted_at IS NULL
     -- O caixa precisa de PIS e COFINS para montar a nota.
     AND r.pis_cst IS NOT NULL AND r.cofins_cst IS NOT NULL;

  -- Cópia bloqueada ou desvinculada do Catálogo: continua com a tributação que tinha guardada.
  IF cp.source_key LIKE 'copy:%' THEN
    SELECT * INTO legacy FROM public.catalog_product_tax t
     WHERE t.catalog_product_id = cp.id AND t.tax_regime = v_regime AND t.state = v_state AND t.deleted_at IS NULL
       AND t.valid_from <= app.local_today()
     ORDER BY t.valid_from DESC LIMIT 1;
    IF legacy.id IS NOT NULL THEN
      RETURN pg_catalog.jsonb_build_object('source', 'copy', 'reason', NULL, 'ncm', v_ncm, 'cest', v_cest, 'message', NULL,
        'entry', (pg_catalog.to_jsonb(legacy) - ARRAY['catalog_product_id', 'tax_regime', 'state', 'created_at', 'updated_at',
                                                       'deleted_at', 'version', 'updated_by', 'trace_id'])
                 || pg_catalog.jsonb_build_object('origin', COALESCE(p.tax_origin, legacy.origin)));
    END IF;
  END IF;

  IF v_ncm IS NULL THEN
    v_reason := 'no_ncm';
    v_message := 'O produto não tem NCM.';
  ELSE
    SELECT true INTO known FROM public.fiscal_ncm n WHERE n.code = v_ncm AND n.active AND n.deleted_at IS NULL;
    SELECT r.* INTO rule FROM public.fiscal_ncm n
      JOIN public.fiscal_ncm_rule r ON r.ncm_id = n.id AND r.state = v_state AND r.deleted_at IS NULL
     WHERE n.code = v_ncm AND n.active AND n.deleted_at IS NULL;
    v_cest := COALESCE(rule.cest, v_cest);
    v_origin := COALESCE(v_origin, own.origin);
    IF known IS NULL THEN
      v_reason := 'ncm_unknown';
      v_message := pg_catalog.format('O NCM %s não está na tabela do Catálogo.', v_ncm);
    ELSIF rule.id IS NULL THEN
      v_reason := 'no_rule';
      v_message := pg_catalog.format('O Catálogo não tem regra do NCM %s em %s.', v_ncm, v_state);
    ELSIF rule.status <> 'ok' THEN
      v_reason := 'incomplete';
      v_message := pg_catalog.format('A regra do NCM %s em %s está incompleta: %s', v_ncm, v_state, rule.message);
    ELSIF v_origin IS NULL THEN
      v_reason := 'no_origin';
      v_message := 'O produto não tem a origem (0 a 8): informe no cadastro.';
    ELSE
      RETURN pg_catalog.jsonb_build_object('source', 'ncm', 'ncm', v_ncm, 'cest', v_cest,
        'reason', CASE WHEN ibs_enabled AND rule.ibs_cbs_cst IS NULL THEN 'no_reform' END,
        'message', CASE WHEN ibs_enabled AND rule.ibs_cbs_cst IS NULL
                        THEN pg_catalog.format('A regra do NCM %s em %s não tem o CST e o cClassTrib do IBS/CBS.', v_ncm, v_state) END,
        'entry', app.fiscal_ncm_rule_entry(rule, v_regime, v_origin));
    END IF;
  END IF;

  -- Sem a regra do NCM: a tributação própria, das notas importadas.
  IF own.id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('source', 'own', 'reason', v_reason, 'ncm', v_ncm, 'cest', v_cest,
      'message', v_message || ' Vale a tributação das notas importadas.',
      'entry', pg_catalog.jsonb_build_object(
        'id', own.id, 'valid_from', (own.source_emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
        'cfop', own.cfop, 'origin', COALESCE(p.tax_origin, own.origin), 'benefit_code', own.benefit_code,
        'icms_cst', own.icms_cst, 'icms_csosn', own.icms_csosn, 'icms_rate', own.icms_rate,
        'pis_cst', own.pis_cst, 'pis_rate', own.pis_rate, 'cofins_cst', own.cofins_cst, 'cofins_rate', own.cofins_rate,
        'own', true));
  END IF;
  RETURN pg_catalog.jsonb_build_object('source', NULL, 'reason', v_reason, 'ncm', v_ncm, 'cest', v_cest, 'message', v_message);
END;
$$;
REVOKE ALL ON FUNCTION app.product_tax_entry(uuid, uuid) FROM PUBLIC;

-- O caixa recebe a tributação pelo NCM (o mesmo formato de antes) e o CEST da regra do NCM.
CREATE OR REPLACE FUNCTION app.pdv_product_data(p_branch_id uuid, p_ids uuid[])
 RETURNS TABLE(id uuid, data jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT ids.id,
         CASE WHEN app.pdv_product_in_scope(ids.id, p_branch_id) THEN pg_catalog.jsonb_build_object(
           'code', p.code,
           'name', p.display_name,
           'unit', p.unit,
           -- Tipo do produto: o caixa só vende revenda e serviço, e o serviço fica fora da nota.
           'kind', p.kind,
           'manufacturer', COALESCE(m.name, p.own_manufacturer),
           'active_ingredient', cp.active_ingredient,
           'controlled_class', cp.controlled_class,
           'ms_registration', cp.ms_registration,
           -- Sem o Catálogo, vale o NCM próprio (vindo da importação das notas); o CEST vem da regra
           -- do NCM no estado da filial.
           'ncm', COALESCE(cp.ncm, p.own_ncm),
           'cest', tax.e ->> 'cest',
           'status', s.status,
           'price', app.effective_price(p.id, p_branch_id),
           'fraction_quantity', p.fraction_quantity,
           'batch_required', app.batch_required(p.id, p_branch_id),
           -- Hierarquia do motor de regras, para o PDV aplicar os descontos automáticos.
           'discount_subject', app.product_discount_subject(p.id),
           -- Desconto máximo em vigor (motor de regras) e até quando vale; vazio é sem regra.
           'max_discount', (SELECT r.value FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'max_discount_until', (SELECT r.valid_to FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'cashback', (SELECT r.value FROM app.resolve_product_rule('cashback', p.id, p_branch_id) r LIMIT 1),
           -- Custo médio da filial (o último do histórico); vazio quando o produto nunca entrou por nota.
           -- O caixa só mostra para quem vê compras.
           'average_cost', (SELECT pc.average_cost FROM public.product_cost pc
                             WHERE pc.product_id = p.id AND pc.branch_id = p_branch_id AND pc.deleted_at IS NULL
                             ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1),
           -- Curva ABC do produto na filial do terminal (A, B, C ou D; vazio é sem curva).
           'abc_curve', (SELECT a.curve FROM public.product_abc a
                          WHERE a.product_id = p.id AND a.branch_id = p_branch_id AND a.deleted_at IS NULL),
           'barcodes', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', pb.id, 'code', pb.code, 'is_primary', pb.is_primary,
                      'fraction_quantity', pb.fraction_quantity) ORDER BY pb.code)
               FROM public.product_barcode pb
              WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.scan_enabled
           ), '[]'::jsonb),
           -- Tributação pelo NCM no estado da filial; sem ela, a própria do cliente (importação).
           'taxes', CASE WHEN tax.e ? 'entry' THEN pg_catalog.jsonb_build_array(tax.e -> 'entry') ELSE '[]'::jsonb END
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.product p ON p.id = ids.id
    LEFT JOIN public.product_branch_status s ON s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN LATERAL (SELECT app.product_tax_entry(p.id, p_branch_id) AS e) AS tax ON p.id IS NOT NULL
$function$;

-- Painel de tributação do produto (retaguarda): a mesma escolha, com o motivo e a origem da regra.
DROP FUNCTION app.resolve_product_tax(uuid, uuid, date);
CREATE FUNCTION app.resolve_product_tax(p_product_id uuid, p_branch_id uuid, p_on date DEFAULT NULL)
RETURNS TABLE (
  status text, tax_regime smallint, state text, tax_id uuid, valid_from date, cfop text, origin smallint, benefit_code text,
  icms_cst text, icms_csosn text, icms_rate numeric, icms_base_reduction numeric, fcp_rate numeric, st_base_mode smallint,
  st_mva numeric, st_rate numeric, st_base_reduction numeric, st_fcp_rate numeric, pis_cst text, pis_rate numeric,
  cofins_cst text, cofins_rate numeric, ibs_cbs_cst text, class_trib text, ibs_state_rate numeric, ibs_city_rate numeric,
  cbs_rate numeric, ibs_cbs_reduction numeric, ibs_state_reduction numeric, ibs_city_reduction numeric, cbs_reduction numeric,
  source text, reason text, message text, ncm text, cest text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN x.e -> 'entry' IS NOT NULL THEN 'ok'
              WHEN x.e ->> 'reason' IN ('no_regime', 'no_state') THEN x.e ->> 'reason'
              ELSE 'no_rule' END,
         c.tax_regime, b.state::text, (t ->> 'id')::uuid, (t ->> 'valid_from')::date, t ->> 'cfop', (t ->> 'origin')::smallint,
         t ->> 'benefit_code', t ->> 'icms_cst', t ->> 'icms_csosn', (t ->> 'icms_rate')::numeric, (t ->> 'icms_base_reduction')::numeric,
         (t ->> 'fcp_rate')::numeric, (t ->> 'st_base_mode')::smallint, (t ->> 'st_mva')::numeric, (t ->> 'st_rate')::numeric,
         (t ->> 'st_base_reduction')::numeric, (t ->> 'st_fcp_rate')::numeric, t ->> 'pis_cst', (t ->> 'pis_rate')::numeric,
         t ->> 'cofins_cst', (t ->> 'cofins_rate')::numeric, t ->> 'ibs_cbs_cst', t ->> 'class_trib',
         (t ->> 'ibs_state_rate')::numeric, (t ->> 'ibs_city_rate')::numeric, (t ->> 'cbs_rate')::numeric,
         (t ->> 'ibs_cbs_reduction')::numeric, (t ->> 'ibs_state_reduction')::numeric, (t ->> 'ibs_city_reduction')::numeric,
         (t ->> 'cbs_reduction')::numeric,
         x.e ->> 'source', x.e ->> 'reason', x.e ->> 'message', x.e ->> 'ncm', x.e ->> 'cest'
    FROM public.product p
    JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    JOIN public.branch b ON b.company_id = c.id AND b.id = p_branch_id AND b.deleted_at IS NULL
    CROSS JOIN LATERAL (SELECT app.product_tax_entry(p.id, p_branch_id) AS e) AS x
    CROSS JOIN LATERAL (SELECT x.e -> 'entry' AS t) AS y
   -- Só o grupo de quem consulta (a função lê como dona, sem a RLS).
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
$$;
REVOKE ALL ON FUNCTION app.resolve_product_tax(uuid, uuid, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.resolve_product_tax(uuid, uuid, date) TO farmaerp_app;

-- Nota de transferência (central): origem e ICMS da regra que vale na filial de origem, e o CEST.
CREATE OR REPLACE FUNCTION app.product_sale_tax(p_product_id uuid, p_branch_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT pg_catalog.jsonb_build_object('origin', t -> 'origin', 'icms_cst', t ->> 'icms_cst', 'icms_csosn', t ->> 'icms_csosn',
                                         'icms_rate', (t ->> 'icms_rate')::numeric, 'cest', x.e ->> 'cest')
      FROM (SELECT app.product_tax_entry(p_product_id, p_branch_id) AS e) AS x
      CROSS JOIN LATERAL (SELECT x.e -> 'entry' AS t) AS y
     WHERE t IS NOT NULL
  ), (
    SELECT pg_catalog.jsonb_build_object('origin', COALESCE(p.tax_origin, r.origin), 'icms_cst', r.icms_cst,
                                         'icms_csosn', r.icms_csosn, 'icms_rate', r.icms_rate)
      FROM public.product_tax_rule r
      JOIN public.product p ON p.id = r.product_id
      JOIN public.branch b ON b.id = p_branch_id
      JOIN public.company c ON c.id = b.company_id
     WHERE r.product_id = p_product_id AND r.tax_regime = c.tax_regime AND r.state = b.state AND r.deleted_at IS NULL
     LIMIT 1
  ))
$$;

-- Cobertura da tributação por filial (Fiscal). As colunas continuam as mesmas:
-- catalog_waiting: a tabela de NCM ainda não foi baixada; catalog_problems: produtos com motivo.
CREATE OR REPLACE FUNCTION app.tax_coverage()
RETURNS TABLE (branch_id uuid, products_total bigint, products_missing bigint, catalog_waiting bigint, catalog_problems bigint, has_catalog_key boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, COUNT(p.id),
         -- Serviço fica fora da NFC-e: não conta como sem tributação.
         COUNT(p.id) FILTER (WHERE p.kind <> 'service' AND NOT (x.e ? 'entry')),
         CASE WHEN EXISTS (SELECT 1 FROM public.fiscal_table_download d
                            WHERE d.kind = 'ncm' AND d.last_ok_at IS NOT NULL AND d.deleted_at IS NULL)
              THEN 0 ELSE COUNT(p.id) FILTER (WHERE p.kind <> 'service') END,
         COUNT(p.id) FILTER (WHERE p.kind <> 'service' AND x.e ->> 'reason' IS NOT NULL),
         EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = b.id AND k.deleted_at IS NULL)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
    LEFT JOIN public.product_branch_status s ON s.branch_id = b.id AND s.deleted_at IS NULL AND s.status <> 'inactive'
    LEFT JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL
    LEFT JOIN LATERAL (SELECT app.product_tax_entry(p.id, b.id) AS e) AS x ON p.id IS NOT NULL
   WHERE b.deleted_at IS NULL
     AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.manage', b.id)
          OR app.has_permission('fiscal.certificate', b.id))
   GROUP BY b.id
$$;

-- Produtos da filial cuja tributação pelo NCM não vale (Fiscal), com o motivo. O status continua
-- nos códigos da tela (no_rule, not_found, incomplete, no_reform); reason tem o motivo exato.
DROP FUNCTION app.catalog_tax_problems(uuid);
CREATE FUNCTION app.catalog_tax_problems(p_branch_id uuid) RETURNS TABLE (
  product_id uuid, product_code bigint, product_name text, status text, message text, fetched_at timestamptz, reason text, ncm text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id, p.code, p.display_name,
         CASE x.e ->> 'reason' WHEN 'ncm_unknown' THEN 'not_found' WHEN 'incomplete' THEN 'incomplete'
                               WHEN 'no_origin' THEN 'incomplete' WHEN 'no_reform' THEN 'no_reform' ELSE 'no_rule' END,
         x.e ->> 'message',
         (SELECT d.last_ok_at FROM public.fiscal_table_download d WHERE d.kind = 'ncm' AND d.deleted_at IS NULL),
         x.e ->> 'reason', x.e ->> 'ncm'
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
    JOIN public.product_branch_status s ON s.branch_id = b.id AND s.deleted_at IS NULL AND s.status <> 'inactive'
    JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL AND p.kind <> 'service'
    CROSS JOIN LATERAL (SELECT app.product_tax_entry(p.id, b.id) AS e) AS x
   -- A permissão já é só da filial do grupo do usuário.
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
     AND app.has_permission('fiscal.view', b.id) AND x.e ->> 'reason' IS NOT NULL
   ORDER BY p.display_name, p.id
   LIMIT 200
$$;
REVOKE ALL ON FUNCTION app.catalog_tax_problems(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_tax_problems(uuid) TO farmaerp_app;

-- Tributação do serviço em cada filial: a NBS do produto (do Catálogo; sem ela, a própria) na
-- tabela baixada. Cada campo vem da regra do município da filial, da regra de todos os municípios
-- ou da NBS, nessa ordem.
DROP FUNCTION app.product_service_tax(uuid);
CREATE FUNCTION app.product_service_tax(p_product_id uuid) RETURNS TABLE (
  branch_id uuid, branch_name text, city_code text, status text, message text, fetched_at timestamptz,
  nbs text, lc116_item text, iss_rate numeric, pis_cst text, pis_rate numeric, cofins_cst text, cofins_rate numeric,
  ibs_cbs_cst text, class_trib text, ibs_state_rate numeric, ibs_city_rate numeric, cbs_rate numeric,
  ibs_state_reduction numeric, ibs_city_reduction numeric, cbs_reduction numeric
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, b.city_code,
         CASE WHEN code.nbs IS NULL OR n.id IS NULL THEN 'no_rule' ELSE 'ok' END,
         CASE WHEN code.nbs IS NULL THEN 'O serviço não tem NBS.'
              WHEN n.id IS NULL THEN pg_catalog.format('A NBS %s não está na tabela do Catálogo.', code.nbs) END,
         (SELECT d.last_ok_at FROM public.fiscal_table_download d WHERE d.kind = 'nbs' AND d.deleted_at IS NULL),
         code.nbs,
         NULLIF(pg_catalog.btrim(n.source_values ->> 'item_lc116'), ''),
         COALESCE(app.fiscal_number(city.v, 'iss_rate'), app.fiscal_number(every.v, 'iss_rate'), app.fiscal_number(n.source_values, 'iss_rate')),
         CASE WHEN app.clean_digits(n.source_values ->> 'cst_pis') ~ '^[0-9]{2}$' THEN app.clean_digits(n.source_values ->> 'cst_pis') END,
         app.fiscal_number(n.source_values, 'pis_rate'),
         CASE WHEN app.clean_digits(n.source_values ->> 'cst_cofins') ~ '^[0-9]{2}$' THEN app.clean_digits(n.source_values ->> 'cst_cofins') END,
         app.fiscal_number(n.source_values, 'cofins_rate'),
         CASE WHEN reform.ok THEN app.clean_digits(n.source_values ->> 'cst_ibs_cbs') END,
         CASE WHEN reform.ok THEN app.clean_digits(n.source_values ->> 'c_class_trib') END,
         CASE WHEN reform.ok THEN COALESCE(app.fiscal_number(n.source_values, 'ibs_uf_rate'), 0) END,
         CASE WHEN reform.ok THEN COALESCE(app.fiscal_number(city.v, 'ibs_mun_rate'), app.fiscal_number(every.v, 'ibs_mun_rate'),
                                           app.fiscal_number(n.source_values, 'ibs_mun_rate'), 0) END,
         CASE WHEN reform.ok THEN COALESCE(app.fiscal_number(n.source_values, 'cbs_rate'), 0) END,
         CASE WHEN reform.ok THEN app.fiscal_number(n.source_values, 'ibs_uf_reduction') END,
         CASE WHEN reform.ok THEN COALESCE(app.fiscal_number(city.v, 'ibs_mun_reduction'), app.fiscal_number(every.v, 'ibs_mun_reduction'),
                                           app.fiscal_number(n.source_values, 'ibs_mun_reduction')) END,
         CASE WHEN reform.ok THEN app.fiscal_number(n.source_values, 'cbs_reduction') END
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    CROSS JOIN LATERAL (
      SELECT COALESCE(CASE WHEN app.clean_digits(cp.external_details ->> 'nbs') ~ '^[0-9]{9}$' THEN app.clean_digits(cp.external_details ->> 'nbs') END,
                      p.own_nbs) AS nbs
    ) AS code
    JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
    LEFT JOIN public.fiscal_nbs n ON n.code = code.nbs AND n.active AND n.deleted_at IS NULL
    LEFT JOIN LATERAL (SELECT m AS v FROM pg_catalog.jsonb_array_elements(n.municipalities) AS m
                        WHERE m ->> 'city_code' = b.city_code LIMIT 1) AS city ON true
    LEFT JOIN LATERAL (SELECT m AS v FROM pg_catalog.jsonb_array_elements(n.municipalities) AS m
                        WHERE m ->> 'city_code' IS NULL LIMIT 1) AS every ON true
    CROSS JOIN LATERAL (
      SELECT app.clean_digits(n.source_values ->> 'cst_ibs_cbs') ~ '^[0-9]{3}$'
             AND app.clean_digits(n.source_values ->> 'c_class_trib') ~ '^[0-9]{6}$' AS ok
    ) AS reform
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage'))
   ORDER BY b.name, b.id
$$;
REVOKE ALL ON FUNCTION app.product_service_tax(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_service_tax(uuid) TO farmaerp_app;

-- Nota de transferência: o CEST vem da regra do NCM no estado da filial de origem.
CREATE OR REPLACE FUNCTION app.transfer_nfe_prepare(p_transfer uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  moved record;
  origin_row public.branch;
  destination_row public.branch;
  company_row public.company;
  destination_company public.company;
  item public.product;
  catalog public.catalog_product;
  rules public.purchase_return_tax_setting;
  numbering public.central_nfe_series;
  sale_tax jsonb;
  st boolean;
  interstate boolean;
  simples boolean;
  cost numeric;
  gtin text;
  tax jsonb;
  gross bigint;
  group_id uuid := app.current_user_group();
BEGIN
  SELECT * INTO moved FROM app.require_transfer_nfe(p_transfer);
  -- Uma emissão de cada vez para a mesma transferência.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_transfer::text, 84));
  IF EXISTS (SELECT 1 FROM public.central_nfe n WHERE n.transfer_group = p_transfer AND n.status IN ('pending', 'authorized') AND n.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Esta transferência já tem NF-e emitida ou em transmissão.'
      USING ERRCODE = 'FA776', DETAIL = pg_catalog.format('transfer %s.', p_transfer);
  END IF;
  SELECT * INTO origin_row FROM public.branch b WHERE b.id = moved.origin;
  SELECT * INTO destination_row FROM public.branch b WHERE b.id = moved.destination;
  SELECT * INTO company_row FROM public.company c WHERE c.id = origin_row.company_id;
  SELECT * INTO destination_company FROM public.company c WHERE c.id = destination_row.company_id;
  -- Transferência fiscal é entre estabelecimentos da mesma empresa (mesma raiz do CNPJ).
  IF pg_catalog.left(origin_row.cnpj, 8) <> pg_catalog.left(destination_row.cnpj, 8) THEN
    RAISE EXCEPTION 'A transferência entre empresas diferentes não tem NF-e de transferência.'
      USING ERRCODE = 'FA777', DETAIL = pg_catalog.format('Origem %s, destino %s.', origin_row.id, destination_row.id);
  END IF;
  IF origin_row.state_registration IS NULL OR origin_row.street IS NULL OR origin_row.street_number IS NULL
     OR origin_row.district IS NULL OR origin_row.city IS NULL OR origin_row.city_code IS NULL OR origin_row.state IS NULL
     OR origin_row.postal_code IS NULL OR company_row.tax_regime IS NULL THEN
    RAISE EXCEPTION 'A filial está sem os dados fiscais completos.'
      USING ERRCODE = 'FA724', DETAIL = pg_catalog.format('branch %s (origem).', origin_row.id);
  END IF;
  IF destination_row.state_registration IS NULL OR destination_row.street IS NULL OR destination_row.street_number IS NULL
     OR destination_row.district IS NULL OR destination_row.city IS NULL OR destination_row.city_code IS NULL
     OR destination_row.state IS NULL OR destination_row.postal_code IS NULL THEN
    RAISE EXCEPTION 'A filial está sem os dados fiscais completos.'
      USING ERRCODE = 'FA724', DETAIL = pg_catalog.format('branch %s (destino).', destination_row.id);
  END IF;

  SELECT * INTO item FROM public.product p WHERE p.id = moved.product_id;
  SELECT * INTO catalog FROM public.catalog_product cp WHERE cp.id = item.catalog_product_id;
  IF COALESCE(catalog.ncm, item.own_ncm) IS NULL THEN
    RAISE EXCEPTION 'O produto da transferência está sem NCM.'
      USING ERRCODE = 'FA779', DETAIL = pg_catalog.format('product %s.', item.id);
  END IF;
  cost := app.average_cost(item.id, origin_row.id);
  IF cost IS NULL OR cost <= 0 THEN
    RAISE EXCEPTION 'O produto não tem custo médio na filial de origem.'
      USING ERRCODE = 'FA778', DETAIL = pg_catalog.format('product %s, branch %s.', item.id, origin_row.id);
  END IF;
  gross := pg_catalog.round(moved.quantity * cost * 100)::bigint;

  SELECT * INTO rules FROM public.purchase_return_tax_setting t WHERE t.branch_id = origin_row.id AND t.deleted_at IS NULL;
  IF rules.id IS NULL THEN
    INSERT INTO public.purchase_return_tax_setting (economic_group_id, branch_id) VALUES (group_id, origin_row.id)
    RETURNING * INTO rules;
  END IF;
  sale_tax := COALESCE(app.product_sale_tax(item.id, origin_row.id), '{}'::jsonb);
  -- ICMS já recolhido por substituição tributária na venda (CSOSN 500 ou CST 10, 30, 60, 70).
  st := sale_tax ->> 'icms_csosn' = '500' OR sale_tax ->> 'icms_cst' IN ('10', '30', '60', '70');
  interstate := origin_row.state::text <> destination_row.state::text;
  simples := company_row.tax_regime IN (1, 4);
  tax := pg_catalog.jsonb_build_object(
    'cfop', CASE WHEN interstate THEN CASE WHEN st THEN rules.transfer_cfop_st_interstate ELSE rules.transfer_cfop_interstate END
                 ELSE CASE WHEN st THEN rules.transfer_cfop_st_internal ELSE rules.transfer_cfop_internal END END,
    'origin', COALESCE((sale_tax ->> 'origin')::integer, 0),
    'pis_cst', rules.pis_cst, 'pis_rate', 0,
    'cofins_cst', rules.cofins_cst, 'cofins_rate', 0
  );
  IF simples THEN
    tax := tax || pg_catalog.jsonb_build_object('icms_csosn', CASE WHEN st THEN rules.simples_csosn_st ELSE rules.simples_csosn END);
  ELSE
    tax := tax || pg_catalog.jsonb_build_object('icms_cst', CASE WHEN st THEN rules.normal_cst_st ELSE rules.normal_cst END);
    IF sale_tax ? 'icms_rate' AND sale_tax ->> 'icms_rate' IS NOT NULL THEN
      tax := tax || pg_catalog.jsonb_build_object('icms_rate', (sale_tax ->> 'icms_rate')::numeric);
    END IF;
  END IF;
  SELECT pb.code INTO gtin FROM public.product_barcode pb
   WHERE pb.product_id = item.id AND pb.deleted_at IS NULL AND NOT pb.is_internal AND app.is_valid_gtin(pb.code)
   ORDER BY pb.is_primary DESC, pb.code LIMIT 1;

  numbering := app.lock_central_nfe_series(group_id, origin_row.id);
  UPDATE public.central_nfe_series SET last_used_number = last_used_number + 1 WHERE id = numbering.id
  RETURNING * INTO numbering;

  RETURN pg_catalog.jsonb_build_object(
    'transferId', p_transfer,
    'branchId', origin_row.id,
    'companyId', origin_row.company_id,
    'state', origin_row.state,
    'series', numbering.series,
    'number', numbering.last_used_number,
    'totalValue', gross / 100.0,
    'input', pg_catalog.jsonb_build_object(
      'issuer', pg_catalog.jsonb_build_object(
        'cnpj', origin_row.cnpj, 'stateRegistration', origin_row.state_registration, 'legalName', company_row.legal_name,
        'tradeName', company_row.trade_name, 'street', origin_row.street, 'number', origin_row.street_number,
        'complement', origin_row.complement, 'district', origin_row.district, 'cityCode', origin_row.city_code,
        'city', origin_row.city, 'uf', origin_row.state, 'postalCode', origin_row.postal_code, 'phone', origin_row.phone,
        'taxRegime', company_row.tax_regime
      ),
      'recipient', pg_catalog.jsonb_build_object(
        'cnpj', destination_row.cnpj, 'name', destination_company.legal_name, 'ieIndicator', 1,
        'stateRegistration', destination_row.state_registration, 'street', destination_row.street,
        'number', destination_row.street_number, 'complement', destination_row.complement, 'district', destination_row.district,
        'cityCode', destination_row.city_code, 'city', destination_row.city, 'uf', destination_row.state,
        'postalCode', destination_row.postal_code, 'phone', destination_row.phone
      ),
      'items', pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'code', item.code::text,
        'gtin', gtin,
        'description', COALESCE(catalog.name, item.display_name),
        'ncm', COALESCE(catalog.ncm, item.own_ncm),
        'cest', COALESCE(sale_tax ->> 'cest', catalog.cest, item.own_cest),
        'unit', item.unit,
        'quantityMilli', pg_catalog.round(moved.quantity * 1000)::bigint,
        'unitPriceCents', pg_catalog.round(cost * 100)::bigint,
        'grossCents', gross,
        'discountCents', 0,
        'tax', tax
      )),
      'series', numbering.series,
      'number', numbering.last_used_number,
      'operation', 'TRANSFERENCIA DE MERCADORIA',
      'purpose', 1,
      'presence', 0,
      'finalConsumer', false,
      'references', '[]'::jsonb,
      'additionalInfo', pg_catalog.format(
        'Transferência entre filiais: de %s para %s, pelo custo médio da origem. Motivo: %s.',
        origin_row.name, destination_row.name, moved.reason)
    )
  );
END;
$$;

-- ===== Situação das tabelas (Fiscal) =====

-- Situação do download de cada tabela, com quantos NCMs/NBS e regras estão guardados.
CREATE FUNCTION app.fiscal_tables_status() RETURNS TABLE (
  kind text, status text, started_at timestamptz, finished_at timestamptz, last_ok_at timestamptz, total integer, changed integer,
  message text, codes bigint, rules bigint
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT (app.has_permission_anywhere('fiscal.view') OR app.has_permission_anywhere('fiscal.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Tabelas fiscais.';
  END IF;
  RETURN QUERY
    SELECT k.kind, d.status, d.started_at, d.finished_at, d.last_ok_at, d.total, d.changed, d.message,
           CASE k.kind WHEN 'ncm' THEN (SELECT pg_catalog.count(*) FROM public.fiscal_ncm n WHERE n.active AND n.deleted_at IS NULL)
                       ELSE (SELECT pg_catalog.count(*) FROM public.fiscal_nbs n WHERE n.active AND n.deleted_at IS NULL) END,
           CASE k.kind WHEN 'ncm' THEN (SELECT pg_catalog.count(*) FROM public.fiscal_ncm_rule r WHERE r.deleted_at IS NULL) END
      FROM (VALUES ('ncm'), ('nbs')) AS k (kind)
      LEFT JOIN public.fiscal_table_download d ON d.kind = k.kind AND d.deleted_at IS NULL
     ORDER BY k.kind DESC;
END;
$$;

-- Quem configura o fiscal (em alguma filial) pode pedir o download na hora.
CREATE FUNCTION app.require_fiscal_tables_refresh() RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('fiscal.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Atualizar as tabelas fiscais.';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.fiscal_tables_status(), app.require_fiscal_tables_refresh() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.fiscal_tables_status(), app.require_fiscal_tables_refresh() TO farmaerp_app;
