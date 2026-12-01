-- Up Migration

-- Catálogo completo no item e tributação de serviço (C3-3).
-- * Todos os campos que o Catálogo manda ficam no item (external_details): descrição, unidade, pesos e
--   medidas, NBS, IPI, classificação tributária, dados do medicamento, Imposto Seletivo etc. A tela do
--   produto mostra; o cadastro novo já vem com a unidade e o tipo (serviço) quando o Catálogo tem.
-- * Serviço (tax_type = service no Catálogo) não usa a regra de ICMS por estado: a tributação vem pelo
--   município da filial (NBS, item da LC 116, ISS, PIS/COFINS e IBS/CBS) e fica em
--   catalog_service_tax, uma linha por item e município, com a situação da última busca.
--   O serviço continua fora da NFC-e (aguarda o contador); isso prepara a NFS-e.

ALTER TABLE catalog_product
  ADD COLUMN external_details jsonb CONSTRAINT catalog_product_external_details_check CHECK (
    jsonb_typeof(external_details) = 'object' AND octet_length(external_details::text) <= 20000
  ),
  ADD COLUMN tax_type text CONSTRAINT catalog_product_tax_type_check CHECK (tax_type IN ('product', 'service'));
CREATE OR REPLACE VIEW v_catalog_product WITH (security_invoker = true) AS
  SELECT * FROM catalog_product WHERE deleted_at IS NULL;

CREATE TABLE catalog_service_tax (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  catalog_product_id uuid NOT NULL REFERENCES catalog_product (id),
  -- Município pelo código IBGE (o da filial).
  city_code text NOT NULL CONSTRAINT catalog_service_tax_city_code_check CHECK (city_code ~ '^[0-9]{7}$'),
  branch_id uuid NOT NULL REFERENCES branch (id),
  fetched_at timestamptz NOT NULL DEFAULT now(),
  item_hash text CONSTRAINT catalog_service_tax_item_hash_check CHECK (item_hash ~ '^[0-9a-f]{64}$'),
  -- ok: gravada; no_rule: o Catálogo não tem a tributação do serviço; not_found: o item saiu de lá;
  -- failed: sem resposta (os valores da última boa continuam).
  status text NOT NULL CONSTRAINT catalog_service_tax_status_check CHECK (status IN ('ok', 'no_rule', 'not_found', 'failed')),
  message text CONSTRAINT catalog_service_tax_message_check CHECK (length(message) <= 500),
  nbs text CONSTRAINT catalog_service_tax_nbs_check CHECK (nbs ~ '^[0-9]{9}$'),
  lc116_item text CONSTRAINT catalog_service_tax_lc116_item_check CHECK (lc116_item ~ '^[0-9]{2}\.[0-9]{2}(\.[0-9]{2})?$'),
  iss_rate numeric(7, 4) CONSTRAINT catalog_service_tax_iss_rate_check CHECK (iss_rate BETWEEN 0 AND 100),
  pis_cst text CONSTRAINT catalog_service_tax_pis_cst_check CHECK (pis_cst ~ '^[0-9]{2}$'),
  pis_rate numeric(7, 4) CONSTRAINT catalog_service_tax_pis_rate_check CHECK (pis_rate BETWEEN 0 AND 100),
  cofins_cst text CONSTRAINT catalog_service_tax_cofins_cst_check CHECK (cofins_cst ~ '^[0-9]{2}$'),
  cofins_rate numeric(7, 4) CONSTRAINT catalog_service_tax_cofins_rate_check CHECK (cofins_rate BETWEEN 0 AND 100),
  ibs_cbs_cst text CONSTRAINT catalog_service_tax_ibs_cbs_cst_check CHECK (ibs_cbs_cst ~ '^[0-9]{3}$'),
  class_trib text CONSTRAINT catalog_service_tax_class_trib_check CHECK (class_trib ~ '^[0-9]{6}$'),
  ibs_state_rate numeric(7, 4) CONSTRAINT catalog_service_tax_ibs_state_rate_check CHECK (ibs_state_rate BETWEEN 0 AND 100),
  ibs_city_rate numeric(7, 4) CONSTRAINT catalog_service_tax_ibs_city_rate_check CHECK (ibs_city_rate BETWEEN 0 AND 100),
  cbs_rate numeric(7, 4) CONSTRAINT catalog_service_tax_cbs_rate_check CHECK (cbs_rate BETWEEN 0 AND 100),
  ibs_state_reduction numeric(7, 4) CONSTRAINT catalog_service_tax_ibs_state_reduction_check CHECK (ibs_state_reduction BETWEEN 0 AND 100),
  ibs_city_reduction numeric(7, 4) CONSTRAINT catalog_service_tax_ibs_city_reduction_check CHECK (ibs_city_reduction BETWEEN 0 AND 100),
  cbs_reduction numeric(7, 4) CONSTRAINT catalog_service_tax_cbs_reduction_check CHECK (cbs_reduction BETWEEN 0 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX catalog_service_tax_item_city_key ON catalog_service_tax (catalog_product_id, city_code) WHERE deleted_at IS NULL;
CREATE INDEX catalog_service_tax_branch_id_idx ON catalog_service_tax (branch_id);
CREATE INDEX catalog_service_tax_fetched_idx ON catalog_service_tax (fetched_at);
CALL app.apply_table_standard('public.catalog_service_tax');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON catalog_service_tax
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('catalog_product_id', 'city_code', 'deleted_at');
-- A aplicação lê e grava só pelas funções.
CREATE POLICY catalog_service_tax_select ON catalog_service_tax FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_catalog_service_tax WITH (security_invoker = true) AS SELECT * FROM catalog_service_tax WHERE deleted_at IS NULL;
GRANT SELECT ON catalog_service_tax, v_catalog_service_tax TO farmaerp_app;

-- Serviços vinculados x municípios das filiais com chave, a buscar (primeira vez, item mudou ou um dia).
CREATE FUNCTION app.catalog_service_tax_due(p_limit integer DEFAULT 200) RETURNS TABLE (
  catalog_product_id uuid, external_id text, city_code text, branch_id uuid, encrypted_key bytea, item_hash text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_catalog_worker();
  RETURN QUERY
    WITH pairs AS (
      SELECT DISTINCT ON (cp.id, b.city_code)
             cp.id AS item_id, pg_catalog.substr(cp.source_key, 10) AS external, b.city_code AS city, b.id AS key_branch,
             k.encrypted_key AS key_value, cp.external_hash AS hash
        FROM public.catalog_product cp
        JOIN public.product p ON p.catalog_product_id = cp.id AND p.deleted_at IS NULL
        JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
        JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL AND b.city_code IS NOT NULL
        JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
         AND NOT cp.external_pending AND cp.tax_type = 'service'
       ORDER BY cp.id, b.city_code, b.created_at, b.id
    )
    SELECT pairs.item_id, pairs.external, pairs.city, pairs.key_branch, pairs.key_value, pairs.hash
      FROM pairs
      LEFT JOIN public.catalog_service_tax s ON s.catalog_product_id = pairs.item_id AND s.city_code = pairs.city AND s.deleted_at IS NULL
     WHERE s.id IS NULL OR s.item_hash IS DISTINCT FROM pairs.hash
        OR s.fetched_at < pg_catalog.now() - interval '23 hours'
     ORDER BY s.fetched_at NULLS FIRST, pairs.item_id, pairs.city
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 200), 1000));
END;
$$;

-- Alíquota do Catálogo (ponto ou vírgula, até quatro casas); fora disso, vazia.
CREATE FUNCTION app.catalog_service_rate(p_values jsonb, p_key text) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN pg_catalog.btrim(COALESCE(p_values ->> p_key, '')) ~ '^[0-9]+([.,][0-9]{1,4})?$'
              THEN pg_catalog.replace(pg_catalog.btrim(p_values ->> p_key), ',', '.')::numeric END
$$;

-- Resultado da busca da tributação do serviço num município. Falha guarda o motivo e mantém os
-- valores da última boa. Valor fora do formato fica vazio (o Catálogo confere na entrada).
CREATE FUNCTION app.catalog_service_tax_apply(p_item_id uuid, p_city_code text, p_branch_id uuid, p_hash text, p_result jsonb) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v jsonb := COALESCE(p_result -> 'values', '{}'::jsonb);
  status text := p_result ->> 'status';
  message text := pg_catalog.left(p_result ->> 'message', 500);
  nbs text := app.clean_digits(v ->> 'nbs');
  lc116 text := pg_catalog.btrim(COALESCE(v ->> 'item_lc116', ''));
  ibs text := app.clean_digits(v ->> 'cst_ibs_cbs');
  class text := app.clean_digits(v ->> 'c_class_trib');
  pis text := app.clean_digits(v ->> 'cst_pis');
  cofins text := app.clean_digits(v ->> 'cst_cofins');
BEGIN
  PERFORM app.require_catalog_worker();
  IF NOT EXISTS (SELECT 1 FROM public.catalog_product cp WHERE cp.id = p_item_id AND cp.deleted_at IS NULL)
     OR status IS NULL OR status NOT IN ('ok', 'not_found', 'failed') OR COALESCE(p_city_code, '') !~ '^[0-9]{7}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tributação de serviço do Catálogo.';
  END IF;
  IF status = 'ok' AND NOT (v ?| ARRAY['item_lc116', 'iss_rate', 'nbs']) THEN
    status := 'no_rule';
    message := 'O Catálogo não tem a tributação deste serviço (NBS, item da LC 116 ou ISS).';
  END IF;
  IF status = 'ok' THEN
    INSERT INTO public.catalog_service_tax AS t (
      catalog_product_id, city_code, branch_id, fetched_at, item_hash, status, message, nbs, lc116_item, iss_rate,
      pis_cst, pis_rate, cofins_cst, cofins_rate, ibs_cbs_cst, class_trib, ibs_state_rate, ibs_city_rate, cbs_rate,
      ibs_state_reduction, ibs_city_reduction, cbs_reduction
    ) VALUES (
      p_item_id, p_city_code, p_branch_id, pg_catalog.now(), p_hash, 'ok', NULL,
      CASE WHEN nbs ~ '^[0-9]{9}$' THEN nbs END,
      CASE WHEN lc116 ~ '^[0-9]{2}\.[0-9]{2}(\.[0-9]{2})?$' THEN lc116 END,
      app.catalog_service_rate(v, 'iss_rate'),
      CASE WHEN pis ~ '^[0-9]{2}$' THEN pis END, app.catalog_service_rate(v, 'pis_rate'),
      CASE WHEN cofins ~ '^[0-9]{2}$' THEN cofins END, app.catalog_service_rate(v, 'cofins_rate'),
      CASE WHEN ibs ~ '^[0-9]{3}$' THEN ibs END, CASE WHEN class ~ '^[0-9]{6}$' THEN class END,
      app.catalog_service_rate(v, 'ibs_uf_rate'), app.catalog_service_rate(v, 'ibs_mun_rate'), app.catalog_service_rate(v, 'cbs_rate'),
      app.catalog_service_rate(v, 'ibs_uf_reduction'), app.catalog_service_rate(v, 'ibs_mun_reduction'), app.catalog_service_rate(v, 'cbs_reduction')
    )
    ON CONFLICT (catalog_product_id, city_code) WHERE deleted_at IS NULL DO UPDATE
       SET branch_id = EXCLUDED.branch_id, fetched_at = EXCLUDED.fetched_at, item_hash = EXCLUDED.item_hash, status = 'ok',
           message = NULL, nbs = EXCLUDED.nbs, lc116_item = EXCLUDED.lc116_item, iss_rate = EXCLUDED.iss_rate,
           pis_cst = EXCLUDED.pis_cst, pis_rate = EXCLUDED.pis_rate, cofins_cst = EXCLUDED.cofins_cst,
           cofins_rate = EXCLUDED.cofins_rate, ibs_cbs_cst = EXCLUDED.ibs_cbs_cst, class_trib = EXCLUDED.class_trib,
           ibs_state_rate = EXCLUDED.ibs_state_rate, ibs_city_rate = EXCLUDED.ibs_city_rate, cbs_rate = EXCLUDED.cbs_rate,
           ibs_state_reduction = EXCLUDED.ibs_state_reduction, ibs_city_reduction = EXCLUDED.ibs_city_reduction,
           cbs_reduction = EXCLUDED.cbs_reduction;
  ELSE
    INSERT INTO public.catalog_service_tax AS t (catalog_product_id, city_code, branch_id, fetched_at, item_hash, status, message)
    VALUES (p_item_id, p_city_code, p_branch_id, pg_catalog.now(), p_hash, status, message)
    ON CONFLICT (catalog_product_id, city_code) WHERE deleted_at IS NULL DO UPDATE
       SET branch_id = EXCLUDED.branch_id, fetched_at = EXCLUDED.fetched_at, item_hash = EXCLUDED.item_hash,
           status = EXCLUDED.status, message = EXCLUDED.message;
  END IF;
  RETURN status;
END;
$$;

-- Tributação do serviço em cada filial do grupo (pelo município dela), para a aba Tributação.
CREATE FUNCTION app.product_service_tax(p_product_id uuid) RETURNS TABLE (
  branch_id uuid, branch_name text, city_code text, status text, message text, fetched_at timestamptz,
  nbs text, lc116_item text, iss_rate numeric, pis_cst text, pis_rate numeric, cofins_cst text, cofins_rate numeric,
  ibs_cbs_cst text, class_trib text, ibs_state_rate numeric, ibs_city_rate numeric, cbs_rate numeric,
  ibs_state_reduction numeric, ibs_city_reduction numeric, cbs_reduction numeric
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, b.city_code, s.status, s.message, s.fetched_at, s.nbs, s.lc116_item, s.iss_rate, s.pis_cst, s.pis_rate,
         s.cofins_cst, s.cofins_rate, s.ibs_cbs_cst, s.class_trib, s.ibs_state_rate, s.ibs_city_rate, s.cbs_rate,
         s.ibs_state_reduction, s.ibs_city_reduction, s.cbs_reduction
    FROM public.product p
    JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
    JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
    LEFT JOIN public.catalog_service_tax s ON s.catalog_product_id = p.catalog_product_id AND s.city_code = b.city_code AND s.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage'))
   ORDER BY b.name, b.id
$$;

REVOKE ALL ON FUNCTION app.catalog_service_tax_due(integer), app.catalog_service_tax_apply(uuid, text, uuid, text, jsonb),
  app.product_service_tax(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_service_tax_due(integer), app.catalog_service_tax_apply(uuid, text, uuid, text, jsonb),
  app.product_service_tax(uuid) TO farmaerp_app;

CREATE OR REPLACE FUNCTION app.catalog_sync_apply(p_items jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  item_key text;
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
       WHERE cp.source_key = item_key AND cp.deleted_at IS NULL;
      changed := changed + 1;
    EXCEPTION WHEN OTHERS THEN
      failures := failures || pg_catalog.jsonb_build_object('sourceKey', item_key, 'reason', pg_catalog.left(SQLERRM, 200));
    END;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('changed', changed, 'failures', failures);
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_copy_item(p_item_id uuid, p_product_id uuid, p_kind text, p_copy_of text) RETURNS uuid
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
    external_hash, external_image_urls, external_images_done, tax_origin, brand, department, copy_kind, copy_of, copy_product_id,
    external_details, tax_type
  ) VALUES (
    'copy:' || pg_catalog.gen_random_uuid()::text, src.name, src.active_ingredient, src.manufacturer_id, src.ms_registration,
    src.controlled_class, src.ncm, src.cest, src.search_text, src.external_hash, src.external_image_urls,
    src.external_images_done, src.tax_origin, src.brand, src.department, p_kind, p_copy_of, p_product_id,
    src.external_details, src.tax_type
  ) RETURNING id INTO new_id;
  PERFORM app.catalog_copy_details(p_item_id, new_id);
  RETURN new_id;
END;
$$;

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
  INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value)
  SELECT p_to, m.state, m.pmc_region, m.value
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

CREATE OR REPLACE FUNCTION app.product_catalog_refreshed(p_product_id uuid, p_item_id uuid) RETURNS jsonb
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
           brand = fresh.brand, department = fresh.department, external_details = fresh.external_details,
           tax_type = fresh.tax_type
     WHERE cp.id = current_item.id;
  ELSE
    -- Vinculado: a próxima volta da tributação busca este item de novo.
    UPDATE public.catalog_tax_fetch f SET item_hash = NULL WHERE f.catalog_product_id = current_item.id AND f.deleted_at IS NULL;
    UPDATE public.catalog_service_tax s SET item_hash = NULL WHERE s.catalog_product_id = current_item.id AND s.deleted_at IS NULL;
  END IF;
  PERFORM app.product_catalog_event(target, 'refreshed', current_item.id, NULL);
  RETURN pg_catalog.jsonb_build_object(
    'item_id', current_item.id,
    'external_id', pg_catalog.substr(fresh.source_key, 10),
    'tax_type', fresh.tax_type,
    -- Serviço: os municípios das filiais com chave (a tributação do serviço é por município).
    'cities', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('city_code', x.city_code, 'branch_id', x.branch_id) ORDER BY x.city_code)
        FROM (
          SELECT DISTINCT ON (b.city_code) b.city_code, b.id AS branch_id
            FROM public.company c
            JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL AND b.city_code IS NOT NULL
            JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
           WHERE c.economic_group_id = target.economic_group_id AND c.deleted_at IS NULL
           ORDER BY b.city_code, b.created_at, b.id
        ) x
    ), '[]'::jsonb),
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

CREATE OR REPLACE FUNCTION app.catalog_refresh_linked() RETURNS integer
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
  UPDATE public.catalog_service_tax s SET item_hash = NULL
    FROM public.product p
    JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
   WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND s.catalog_product_id = cp.id AND s.deleted_at IS NULL;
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

CREATE OR REPLACE FUNCTION app.catalog_tax_due(p_limit integer DEFAULT 200) RETURNS TABLE (
  catalog_product_id uuid, external_id text, state text, branch_id uuid, encrypted_key bytea, item_hash text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_catalog_worker();
  RETURN QUERY
    WITH pairs AS (
      SELECT DISTINCT ON (cp.id, b.state)
             cp.id AS item_id, pg_catalog.substr(cp.source_key, 10) AS external, b.state::text AS uf, b.id AS key_branch,
             k.encrypted_key AS key_value, cp.external_hash AS hash
        FROM public.catalog_product cp
        JOIN public.product p ON p.catalog_product_id = cp.id AND p.deleted_at IS NULL
        JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
        JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL AND b.state IS NOT NULL
        JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
         AND NOT cp.external_pending
         -- Serviço não tem regra de ICMS por estado: a tributação dele vem por município.
         AND cp.tax_type IS DISTINCT FROM 'service'
       ORDER BY cp.id, b.state, b.created_at, b.id
    )
    SELECT pairs.item_id, pairs.external, pairs.uf, pairs.key_branch, pairs.key_value, pairs.hash
      FROM pairs
      LEFT JOIN public.catalog_tax_fetch f ON f.catalog_product_id = pairs.item_id AND f.state = pairs.uf AND f.deleted_at IS NULL
     WHERE f.id IS NULL OR f.item_hash IS DISTINCT FROM pairs.hash
        OR f.fetched_at < pg_catalog.now() - interval '23 hours'
     ORDER BY f.fetched_at NULLS FIRST, pairs.item_id, pairs.uf
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 200), 1000));
END;
$$;

CREATE OR REPLACE FUNCTION app.tax_coverage()
RETURNS TABLE (branch_id uuid, products_total bigint, products_missing bigint, catalog_waiting bigint, catalog_problems bigint, has_catalog_key boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, COUNT(p.id),
         -- Serviço fica fora da NFC-e: não conta como sem tributação.
         COUNT(p.id) FILTER (WHERE p.kind <> 'service' AND NOT EXISTS (
           SELECT 1 FROM public.catalog_product_tax t
            WHERE t.catalog_product_id = p.catalog_product_id AND t.tax_regime = c.tax_regime AND t.state = b.state
              AND t.valid_from <= app.local_today() AND t.deleted_at IS NULL
         )),
         -- Vinculados ao Catálogo e ainda sem a primeira busca neste estado.
         COUNT(p.id) FILTER (WHERE p.catalog_product_id IS NOT NULL AND EXISTS (
           SELECT 1 FROM public.catalog_product cp
            WHERE cp.id = p.catalog_product_id AND cp.source_key LIKE 'catalogo:%' AND cp.tax_type IS DISTINCT FROM 'service'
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

DROP FUNCTION app.search_catalog(text, integer);
CREATE FUNCTION app.search_catalog(p_query text, p_limit integer DEFAULT 20)
RETURNS TABLE (
  id uuid, name text, active_ingredient text, manufacturer text, ms_registration text,
  controlled_class text, ncm text, cest text, barcodes text[], product_id uuid, pending boolean,
  brand text, department text, unit text, tax_type text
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
         cp.external_pending, cp.brand, cp.department,
         pg_catalog.left(pg_catalog.btrim(cp.external_details ->> 'unit'), 10), COALESCE(cp.tax_type, 'product')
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
REVOKE ALL ON FUNCTION app.search_catalog(text, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.search_catalog(text, integer) TO farmaerp_app;

DROP FUNCTION app.catalog_items(text[]);
CREATE FUNCTION app.catalog_items(p_source_keys text[])
RETURNS TABLE (
  id uuid, name text, active_ingredient text, manufacturer text, ms_registration text,
  controlled_class text, ncm text, cest text, barcodes text[], product_id uuid, pending boolean,
  brand text, department text, unit text, tax_type text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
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
         cp.external_pending, cp.brand, cp.department,
         pg_catalog.left(pg_catalog.btrim(cp.external_details ->> 'unit'), 10), COALESCE(cp.tax_type, 'product')
    FROM pg_catalog.unnest(p_source_keys[1:50]) WITH ORDINALITY AS k(source_key, n)
    JOIN public.catalog_product cp ON cp.source_key = k.source_key AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
   ORDER BY k.n
$$;
REVOKE ALL ON FUNCTION app.catalog_items(text[]) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_items(text[]) TO farmaerp_app;
