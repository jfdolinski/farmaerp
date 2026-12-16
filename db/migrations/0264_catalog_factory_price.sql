-- Up Migration

-- Preço fábrica e PMC por estado vindos do Catálogo. Cada item da API do Catálogo traz a lista
-- "pmc" ([{uf, pmc, factory_price}]); a sincronização grava uma linha nova por estado só quando o
-- PMC ou o preço fábrica mudam (as anteriores ficam como histórico). A filial usa o do estado dela.

ALTER TABLE public.catalog_product_pmc
  ADD COLUMN factory_price numeric(12, 2) CONSTRAINT catalog_product_pmc_factory_check CHECK (factory_price > 0);

DROP TRIGGER block_immutable_columns ON public.catalog_product_pmc;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON public.catalog_product_pmc
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('catalog_product_id', 'state', 'pmc_region', 'value', 'factory_price');

-- A view foi criada com "*": a coluna nova entra no fim.
CREATE OR REPLACE VIEW public.v_catalog_product_pmc WITH (security_invoker = true) AS
  SELECT * FROM public.catalog_product_pmc WHERE deleted_at IS NULL;

-- Preço fábrica do produto no estado (e região), pelo Catálogo: a linha mais recente do estado.
CREATE FUNCTION app.effective_factory_price(p_product_id uuid, p_state text, p_region text) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT cm.factory_price
    FROM public.catalog_product_pmc cm
    JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id
   WHERE p.id = p_product_id AND cm.state = p_state AND cm.deleted_at IS NULL
     AND (cm.pmc_region IS NOT DISTINCT FROM p_region OR cm.pmc_region IS NULL)
   ORDER BY (cm.pmc_region IS NOT DISTINCT FROM p_region) DESC, cm.created_at DESC, cm.id DESC
   LIMIT 1
$$;

-- Grade do cadastro: agora com o preço fábrica do estado da filial.
DROP FUNCTION app.product_branch_grid(uuid);
CREATE FUNCTION app.product_branch_grid(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, state text, pmc_region text, status text,
  exception_price numeric, effective_price numeric, pmc numeric, above_pmc boolean, factory_price numeric
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT computed.branch_id, computed.name, computed.state, computed.pmc_region, computed.status,
         computed.exception_price, computed.effective_price, computed.pmc,
         COALESCE(computed.uses_pmc AND computed.effective_price > computed.pmc, false),
         computed.factory_price
    FROM (
      SELECT s.branch_id, b.name, b.state::text AS state, b.pmc_region, s.status, p.uses_pmc,
             (SELECT pp.price FROM public.product_price pp
               WHERE pp.product_id = p.id AND pp.branch_id = s.branch_id AND pp.deleted_at IS NULL
               ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) AS exception_price,
             app.effective_price(p.id, s.branch_id) AS effective_price,
             app.effective_pmc(p.id, b.state, b.pmc_region) AS pmc,
             app.effective_factory_price(p.id, b.state, b.pmc_region) AS factory_price
        FROM public.product_branch_status s
        JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL
        JOIN public.branch b ON b.id = s.branch_id AND b.deleted_at IS NULL
       WHERE s.product_id = p_product_id AND s.deleted_at IS NULL
    ) AS computed
   ORDER BY computed.name
$$;

REVOKE ALL ON FUNCTION app.effective_factory_price(uuid, text, text), app.product_branch_grid(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.effective_factory_price(uuid, text, text), app.product_branch_grid(uuid) TO farmaerp_app;

-- PMC e preço fábrica de um item do Catálogo ([{state, value, factoryPrice}]). Estado fora da
-- lista ou PMC inválido é ignorado; grava só o que mudou desde a última linha do estado.
CREATE FUNCTION app.catalog_apply_pmc(p_item_id uuid, p_pmc jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  entry jsonb;
  v_state text;
  v_value numeric;
  v_factory numeric;
  v_last_value numeric;
  v_last_factory numeric;
BEGIN
  IF pg_catalog.jsonb_typeof(p_pmc) IS DISTINCT FROM 'array' THEN
    RETURN;
  END IF;
  FOR entry IN SELECT value FROM pg_catalog.jsonb_array_elements(p_pmc) AS value LOOP
    v_state := pg_catalog.upper(pg_catalog.btrim(entry ->> 'state'));
    IF v_state IS NULL OR v_state NOT IN ('AC', 'AL', 'AM', 'AP', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MG', 'MS', 'MT', 'PA',
                                          'PB', 'PE', 'PI', 'PR', 'RJ', 'RN', 'RO', 'RR', 'RS', 'SC', 'SE', 'SP', 'TO') THEN
      CONTINUE;
    END IF;
    v_value := CASE WHEN pg_catalog.jsonb_typeof(entry -> 'value') = 'number' THEN pg_catalog.round((entry ->> 'value')::numeric, 2) END;
    v_factory := CASE WHEN pg_catalog.jsonb_typeof(entry -> 'factoryPrice') = 'number'
                      THEN pg_catalog.round((entry ->> 'factoryPrice')::numeric, 2) END;
    IF v_value IS NULL OR v_value <= 0 OR v_value > 9999999999 THEN
      CONTINUE;
    END IF;
    IF v_factory IS NOT NULL AND (v_factory <= 0 OR v_factory > 9999999999) THEN
      v_factory := NULL;
    END IF;
    SELECT cm.value, cm.factory_price INTO v_last_value, v_last_factory
      FROM public.catalog_product_pmc cm
     WHERE cm.catalog_product_id = p_item_id AND cm.state = v_state AND cm.pmc_region IS NULL AND cm.deleted_at IS NULL
     ORDER BY cm.created_at DESC, cm.id DESC LIMIT 1;
    IF NOT FOUND OR v_last_value IS DISTINCT FROM v_value OR v_last_factory IS DISTINCT FROM v_factory THEN
      INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value, factory_price)
      VALUES (p_item_id, v_state, NULL, v_value, v_factory);
    END IF;
  END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION app.catalog_apply_pmc(uuid, jsonb) FROM PUBLIC;

-- Sincronização: grava também o PMC e o preço fábrica de cada item.
CREATE OR REPLACE FUNCTION app.catalog_sync_apply(p_items jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  item_key text;
  item_id uuid;
  codes text[];
  ms text;
  ncm text;
  cest text;
  controlled text;
  origin text;
  changed integer := 0;
  failures jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_catalog_worker();
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Itens do Catálogo.';
  END IF;
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) AS value LOOP
    item_key := item ->> 'sourceKey';
    BEGIN
      -- Item sem nome é recusado pela própria tabela do Catálogo.
      IF item_key IS NULL OR item_key !~ '^catalogo:[0-9]{1,12}$' THEN
        RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Item sem a chave do catálogo externo.';
      END IF;
      codes := ARRAY(
        SELECT DISTINCT pg_catalog.btrim(value) FROM pg_catalog.jsonb_array_elements_text(COALESCE(item -> 'barcodes', '[]')) AS value
         WHERE app.is_valid_gtin(pg_catalog.btrim(value))
      );
      ms := app.clean_digits(item ->> 'msRegistration');
      ncm := app.clean_digits(item ->> 'ncm');
      cest := app.clean_digits(item ->> 'cest');
      origin := pg_catalog.btrim(item ->> 'origin');
      controlled := CASE WHEN pg_catalog.lower(pg_catalog.btrim(item ->> 'controlledClass')) = 'antimicrobiano' THEN 'antimicrobial'
                         ELSE pg_catalog.upper(pg_catalog.btrim(item ->> 'controlledClass')) END;
      -- O código que agora é de outro item sai do antigo (o catálogo juntou ou corrigiu cadastros).
      UPDATE public.catalog_product_barcode cb SET deleted_at = pg_catalog.clock_timestamp()
        FROM public.catalog_product other
       WHERE other.id = cb.catalog_product_id AND other.source_key <> item_key
         AND cb.code = ANY (codes) AND cb.deleted_at IS NULL;
      PERFORM app.upsert_catalog_product(pg_catalog.jsonb_build_object(
        'sourceKey', item_key,
        'name', pg_catalog.left(app.clean_text(item ->> 'name'), 300),
        'manufacturer', pg_catalog.left(app.clean_text(item ->> 'manufacturer'), 150),
        'activeIngredient', pg_catalog.left(app.clean_text(item ->> 'activeIngredient'), 500),
        'msRegistration', CASE WHEN ms ~ '^[0-9]{9,13}$' THEN ms END,
        'controlledClass', CASE WHEN controlled IN ('A1', 'A2', 'A3', 'B1', 'B2', 'C1', 'C2', 'C3', 'C4', 'C5', 'D1', 'antimicrobial')
                                THEN controlled END,
        'ncm', CASE WHEN ncm ~ '^[0-9]{8}$' THEN ncm END,
        'cest', CASE WHEN cest ~ '^[0-9]{7}$' THEN cest END,
        'barcodes', pg_catalog.to_jsonb(codes)
      ));
      UPDATE public.catalog_product cp
         SET external_pending = COALESCE((item ->> 'pending')::boolean, false),
             external_removed_at = NULL,
             external_hash = item ->> 'hash',
             external_image_urls = ARRAY(
               SELECT value FROM pg_catalog.jsonb_array_elements_text(COALESCE(item -> 'images', '[]')) WITH ORDINALITY AS i(value, n)
                ORDER BY n LIMIT 20
             ),
             tax_origin = CASE WHEN origin ~ '^[0-8]$' THEN origin::smallint END,
             brand = pg_catalog.left(app.clean_text(item ->> 'brand'), 150),
             department = pg_catalog.left(app.clean_text(item ->> 'department'), 150),
             -- Todos os campos do Catálogo (descrição, unidade, medidas, medicamento, IPI, IS...).
             external_details = CASE WHEN pg_catalog.jsonb_typeof(item -> 'details') = 'object' THEN item -> 'details' END,
             tax_type = CASE WHEN item ->> 'taxType' IN ('product', 'service') THEN item ->> 'taxType' END
       WHERE cp.source_key = item_key AND cp.deleted_at IS NULL
      RETURNING cp.id INTO item_id;
      -- PMC e preço fábrica por estado.
      IF item_id IS NOT NULL THEN
        PERFORM app.catalog_apply_pmc(item_id, item -> 'pmc');
      END IF;
      changed := changed + 1;
    EXCEPTION WHEN OTHERS THEN
      failures := failures || pg_catalog.jsonb_build_object('sourceKey', item_key, 'reason', pg_catalog.left(SQLERRM, 200));
    END;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('changed', changed, 'failures', failures);
END;
$$;

-- Cópia própria do item (bloquear/desvincular) leva o preço fábrica junto.
CREATE OR REPLACE FUNCTION app.catalog_copy_details(p_from uuid, p_to uuid) RETURNS void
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
  INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value, factory_price)
  SELECT p_to, m.state, m.pmc_region, m.value, m.factory_price
    FROM public.catalog_product_pmc m
   WHERE m.catalog_product_id = p_from AND m.deleted_at IS NULL;
  INSERT INTO public.catalog_service_tax (
    catalog_product_id, city_code, branch_id, fetched_at, item_hash, status, message, nbs, lc116_item, iss_rate,
    pis_cst, pis_rate, cofins_cst, cofins_rate, ibs_cbs_cst, class_trib, ibs_state_rate, ibs_city_rate, cbs_rate,
    ibs_state_reduction, ibs_city_reduction, cbs_reduction
  )
  SELECT p_to, s.city_code, s.branch_id, s.fetched_at, s.item_hash, s.status, s.message, s.nbs, s.lc116_item, s.iss_rate,
         s.pis_cst, s.pis_rate, s.cofins_cst, s.cofins_rate, s.ibs_cbs_cst, s.class_trib, s.ibs_state_rate, s.ibs_city_rate,
         s.cbs_rate, s.ibs_state_reduction, s.ibs_city_reduction, s.cbs_reduction
    FROM public.catalog_service_tax s
   WHERE s.catalog_product_id = p_from AND s.deleted_at IS NULL;
END;
$$;
