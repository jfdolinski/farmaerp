-- NF-e emitidas pela central (devolução ao fornecedor e transferência entre filiais) passam a ler o
-- cadastro de operações (0254): a natureza da operação e a finalidade da nota vêm da operação que tem
-- o CFOP usado. Os CFOP por filial continuam em purchase_return_tax_setting, onde se escolhe qual usar
-- em cada situação (dentro ou fora do estado, com ou sem ST); ao trocar um deles, o banco exige que o
-- CFOP esteja na operação certa do cadastro.

-- Nome (natureza da operação) e finalidade para uma NF-e da central: os da operação de saída, ativa e
-- do tipo esperado, que tem o CFOP. Sem ela (CFOP fora do cadastro, operação inativa ou de outro tipo),
-- valem os padrões de sempre.
CREATE FUNCTION app.nfe_operation(p_group_id uuid, p_cfop text, p_kind text, p_default_name text, p_default_purpose integer)
RETURNS TABLE (name text, purpose integer, operation_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(o.name, p_default_name), COALESCE(o.purpose::integer, p_default_purpose), o.id
    FROM (SELECT 1) one
    LEFT JOIN public.fiscal_operation o
      ON o.id = app.fiscal_operation_for_cfop(p_group_id, p_cfop) AND o.direction = 'exit' AND o.kind = p_kind
$$;

-- NF-e de devolução ao fornecedor.
CREATE OR REPLACE FUNCTION app.return_nfe_prepare(p_return_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  ret public.purchase_return;
  invoice public.purchase_invoice;
  supplier public.supplier;
  branch_row public.branch;
  company_row public.company;
  rules public.purchase_return_tax_setting;
  numbering public.central_nfe_series;
  interstate boolean;
  simples boolean;
  items jsonb := '[]'::jsonb;
  line record;
  st boolean;
  icms jsonb;
  tax jsonb;
  certificate record;
BEGIN
  SELECT * INTO ret FROM public.purchase_return r
   WHERE r.id = p_return_id AND r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL
   FOR UPDATE;
  IF ret.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_return %s.', p_return_id);
  END IF;
  PERFORM app.require_purchase_permission('fiscal.nfe_issue', ret.branch_id);
  IF EXISTS (SELECT 1 FROM public.central_nfe n WHERE n.purchase_return_id = ret.id AND n.status IN ('pending', 'authorized') AND n.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Esta devolução já tem NF-e emitida ou em transmissão.'
      USING ERRCODE = 'FA773', DETAIL = pg_catalog.format('purchase_return %s.', ret.id);
  END IF;
  SELECT * INTO invoice FROM public.purchase_invoice i WHERE i.id = ret.invoice_id;
  SELECT * INTO supplier FROM public.supplier s WHERE s.id = invoice.supplier_id;
  SELECT * INTO branch_row FROM public.branch b WHERE b.id = ret.branch_id;
  SELECT * INTO company_row FROM public.company c WHERE c.id = branch_row.company_id;
  IF branch_row.state_registration IS NULL OR branch_row.street IS NULL OR branch_row.street_number IS NULL
     OR branch_row.district IS NULL OR branch_row.city IS NULL OR branch_row.city_code IS NULL OR branch_row.state IS NULL
     OR branch_row.postal_code IS NULL OR company_row.tax_regime IS NULL THEN
    RAISE EXCEPTION 'A filial está sem os dados fiscais completos.'
      USING ERRCODE = 'FA724', DETAIL = pg_catalog.format('branch %s.', branch_row.id);
  END IF;
  IF supplier.id IS NULL OR supplier.cnpj IS NULL OR supplier.street IS NULL OR supplier.street_number IS NULL
     OR supplier.district IS NULL OR supplier.city IS NULL OR supplier.city_code IS NULL OR supplier.state IS NULL
     OR supplier.postal_code IS NULL THEN
    RAISE EXCEPTION 'O cadastro do fornecedor está sem o endereço completo para a NF-e.'
      USING ERRCODE = 'FA771', DETAIL = pg_catalog.format('supplier %s.', invoice.supplier_id);
  END IF;
  SELECT * INTO rules FROM public.purchase_return_tax_setting t WHERE t.branch_id = ret.branch_id AND t.deleted_at IS NULL;
  IF rules.id IS NULL THEN
    INSERT INTO public.purchase_return_tax_setting (economic_group_id, branch_id) VALUES (ret.economic_group_id, ret.branch_id)
    RETURNING * INTO rules;
  END IF;
  interstate := supplier.state::text <> branch_row.state::text;
  simples := company_row.tax_regime IN (1, 4);

  FOR line IN
    SELECT ri.*, it.item_number, it.description, it.barcode, it.ncm, it.cest, it.unit AS invoice_unit, it.quantity AS item_quantity,
           it.st_value AS item_st, it.fcp_st_value AS item_fcp_st, p.code AS product_code
      FROM public.purchase_return_item ri
      JOIN public.purchase_invoice_item it ON it.id = ri.invoice_item_id
      JOIN public.product p ON p.id = ri.product_id
     WHERE ri.return_id = ret.id AND ri.deleted_at IS NULL
     ORDER BY it.item_number, ri.id
  LOOP
    IF line.ncm IS NULL THEN
      RAISE EXCEPTION 'Um item da devolução está sem NCM na nota de compra.'
        USING ERRCODE = 'FA774', DETAIL = pg_catalog.format('Item %s da nota %s.', line.item_number, invoice.id);
    END IF;
    st := line.item_st > 0 OR line.item_fcp_st > 0;
    icms := app.purchase_item_icms(invoice, line.item_number);
    tax := pg_catalog.jsonb_build_object(
      'cfop', CASE WHEN interstate THEN CASE WHEN st THEN rules.cfop_st_interstate ELSE rules.cfop_interstate END
                   ELSE CASE WHEN st THEN rules.cfop_st_internal ELSE rules.cfop_internal END END,
      'origin', COALESCE((icms ->> 'orig')::integer, 0),
      'pis_cst', rules.pis_cst, 'pis_rate', 0,
      'cofins_cst', rules.cofins_cst, 'cofins_rate', 0
    );
    IF simples THEN
      tax := tax || pg_catalog.jsonb_build_object('icms_csosn', CASE WHEN st THEN rules.simples_csosn_st ELSE rules.simples_csosn END);
    ELSE
      tax := tax || pg_catalog.jsonb_build_object('icms_cst', CASE WHEN st THEN rules.normal_cst_st ELSE rules.normal_cst END);
      IF icms ? 'pICMS' THEN
        tax := tax || pg_catalog.jsonb_build_object('icms_rate', (icms ->> 'pICMS')::numeric);
      END IF;
    END IF;
    items := items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'code', line.product_code::text,
      'gtin', line.barcode,
      'description', line.description,
      'ncm', line.ncm,
      'cest', line.cest,
      'unit', line.invoice_unit,
      'quantityMilli', pg_catalog.round(line.invoice_quantity * 1000)::bigint,
      'unitPriceCents', pg_catalog.round(line.unit_price * 100)::bigint,
      'grossCents', pg_catalog.round(line.products_value * 100)::bigint,
      'discountCents', pg_catalog.round(line.discount_value * 100)::bigint,
      'freightCents', pg_catalog.round(line.freight_value * 100)::bigint,
      'insuranceCents', pg_catalog.round(line.insurance_value * 100)::bigint,
      -- ICMS-ST e FCP-ST devolvidos vão em outras despesas (a confirmar com o contador).
      'otherCents', pg_catalog.round((line.other_value + line.st_value + line.fcp_st_value) * 100)::bigint,
      'ipiReturnedCents', pg_catalog.round(line.ipi_value * 100)::bigint,
      'returnPercent', LEAST(pg_catalog.round(line.invoice_quantity / NULLIF(line.item_quantity, 0) * 100, 2), 100),
      'tax', tax
    ));
  END LOOP;

  numbering := app.lock_central_nfe_series(ret.economic_group_id, ret.branch_id);
  UPDATE public.central_nfe_series SET last_used_number = last_used_number + 1 WHERE id = numbering.id
  RETURNING * INTO numbering;

  SELECT bc.encrypted_pfx, bc.encrypted_password INTO certificate
    FROM public.branch_certificate bc WHERE bc.branch_id = ret.branch_id AND bc.deleted_at IS NULL;

  RETURN pg_catalog.jsonb_build_object(
    'returnId', ret.id,
    'branchId', ret.branch_id,
    'companyId', branch_row.company_id,
    'state', branch_row.state,
    'series', numbering.series,
    'number', numbering.last_used_number,
    'totalValue', ret.total_value,
    'hasCertificate', certificate.encrypted_pfx IS NOT NULL,
    'input', pg_catalog.jsonb_build_object(
      'issuer', pg_catalog.jsonb_build_object(
        'cnpj', branch_row.cnpj, 'stateRegistration', branch_row.state_registration, 'legalName', company_row.legal_name,
        'tradeName', company_row.trade_name, 'street', branch_row.street, 'number', branch_row.street_number,
        'complement', branch_row.complement, 'district', branch_row.district, 'cityCode', branch_row.city_code,
        'city', branch_row.city, 'uf', branch_row.state, 'postalCode', branch_row.postal_code, 'phone', branch_row.phone,
        'taxRegime', company_row.tax_regime
      ),
      'recipient', pg_catalog.jsonb_build_object(
        'cnpj', supplier.cnpj, 'name', supplier.legal_name,
        'ieIndicator', CASE WHEN supplier.state_registration IS NULL THEN 9 ELSE 1 END,
        'stateRegistration', supplier.state_registration, 'street', supplier.street, 'number', supplier.street_number,
        'complement', supplier.complement, 'district', supplier.district, 'cityCode', supplier.city_code, 'city', supplier.city,
        'uf', supplier.state, 'postalCode', supplier.postal_code, 'phone', supplier.phone, 'email', supplier.email
      ),
      'items', items,
      'series', numbering.series,
      'number', numbering.last_used_number,
      -- Natureza da operação e finalidade: da operação do cadastro que tem o CFOP da devolução.
      'operation', (SELECT o.name FROM app.nfe_operation(ret.economic_group_id,
                      CASE WHEN interstate THEN rules.cfop_interstate ELSE rules.cfop_internal END,
                      'purchase_return', 'DEVOLUCAO DE COMPRA', 4) o),
      'purpose', (SELECT o.purpose FROM app.nfe_operation(ret.economic_group_id,
                    CASE WHEN interstate THEN rules.cfop_interstate ELSE rules.cfop_internal END,
                    'purchase_return', 'DEVOLUCAO DE COMPRA', 4) o),
      'presence', 0,
      'finalConsumer', false,
      'references', pg_catalog.jsonb_build_array(invoice.access_key),
      'additionalInfo', pg_catalog.format(
        'Devolução %s da NF-e %s série %s de %s. Motivo: %s. ICMS-ST e FCP-ST devolvidos informados em outras despesas.',
        ret.number, invoice.number, invoice.series, invoice.emitter_name, ret.reason)
    )
  );
END;
$$;

-- NF-e de transferência entre filiais.
CREATE OR REPLACE FUNCTION app.transfer_nfe_prepare(p_transfer uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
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
      -- Natureza da operação e finalidade: da operação do cadastro que tem o CFOP da transferência.
      'operation', (SELECT o.name FROM app.nfe_operation(group_id,
                      CASE WHEN interstate THEN rules.transfer_cfop_interstate ELSE rules.transfer_cfop_internal END,
                      'transfer', 'TRANSFERENCIA DE MERCADORIA', 1) o),
      'purpose', (SELECT o.purpose FROM app.nfe_operation(group_id,
                    CASE WHEN interstate THEN rules.transfer_cfop_interstate ELSE rules.transfer_cfop_internal END,
                    'transfer', 'TRANSFERENCIA DE MERCADORIA', 1) o),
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

-- Grava os padrões da filial.
CREATE OR REPLACE FUNCTION app.set_return_tax_setting(p_branch_id uuid, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  target public.branch := app.require_return_tax_manage(p_branch_id);
  current public.purchase_return_tax_setting;
  wanted jsonb;
  v_key text;
BEGIN
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) <> 'object' THEN
    RAISE EXCEPTION 'Este padrão fiscal da devolução não é aceito.' USING ERRCODE = 'FA775', DETAIL = 'Dados fora do formato.';
  END IF;
  SELECT * INTO current FROM public.purchase_return_tax_setting t
   WHERE t.branch_id = target.id AND t.deleted_at IS NULL FOR UPDATE;
  SELECT app.return_tax_values(current) || COALESCE(pg_catalog.jsonb_object_agg(e.key, pg_catalog.btrim(e.value #>> '{}')), '{}'::jsonb)
    INTO wanted
    FROM pg_catalog.jsonb_each(p_data) e
   WHERE e.key IN (SELECT pg_catalog.jsonb_object_keys(app.return_tax_defaults()))
     AND pg_catalog.jsonb_typeof(e.value) IN ('string', 'number');
  -- CFOP trocado precisa estar na operação certa do cadastro (devolução de compra ou transferência, de saída
  -- e ativa). O que já estava gravado continua valendo.
  FOREACH v_key IN ARRAY ARRAY['cfop_internal', 'cfop_interstate', 'cfop_st_internal', 'cfop_st_interstate',
                               'transfer_cfop_internal', 'transfer_cfop_interstate', 'transfer_cfop_st_internal',
                               'transfer_cfop_st_interstate'] LOOP
    IF (wanted ->> v_key) IS DISTINCT FROM (app.return_tax_values(current) ->> v_key)
       AND (wanted ->> v_key) ~ '^[56][0-9]{3}$'
       AND NOT EXISTS (
         SELECT 1 FROM public.fiscal_operation_cfop c
           JOIN public.fiscal_operation o ON o.id = c.operation_id AND o.deleted_at IS NULL AND o.is_active AND o.direction = 'exit'
          WHERE c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL AND c.cfop = wanted ->> v_key
            AND o.kind = CASE WHEN v_key LIKE 'transfer%' THEN 'transfer' ELSE 'purchase_return' END) THEN
      RAISE EXCEPTION 'O CFOP escolhido não está na operação do cadastro de operações.'
        USING ERRCODE = 'FA330', DETAIL = pg_catalog.format('%s = %s.', v_key, wanted ->> v_key);
    END IF;
  END LOOP;
  BEGIN
    IF current.id IS NULL THEN
      INSERT INTO public.purchase_return_tax_setting (economic_group_id, branch_id) VALUES (app.current_user_group(), target.id)
      RETURNING * INTO current;
    END IF;
    UPDATE public.purchase_return_tax_setting t
       SET cfop_internal = wanted ->> 'cfop_internal', cfop_interstate = wanted ->> 'cfop_interstate',
           cfop_st_internal = wanted ->> 'cfop_st_internal', cfop_st_interstate = wanted ->> 'cfop_st_interstate',
           simples_csosn = wanted ->> 'simples_csosn', simples_csosn_st = wanted ->> 'simples_csosn_st',
           normal_cst = wanted ->> 'normal_cst', normal_cst_st = wanted ->> 'normal_cst_st',
           pis_cst = wanted ->> 'pis_cst', cofins_cst = wanted ->> 'cofins_cst',
           transfer_cfop_internal = wanted ->> 'transfer_cfop_internal',
           transfer_cfop_interstate = wanted ->> 'transfer_cfop_interstate',
           transfer_cfop_st_internal = wanted ->> 'transfer_cfop_st_internal',
           transfer_cfop_st_interstate = wanted ->> 'transfer_cfop_st_interstate'
     WHERE t.id = current.id
    RETURNING * INTO current;
  EXCEPTION WHEN check_violation OR not_null_violation THEN
    RAISE EXCEPTION 'Este padrão fiscal da devolução não é aceito.'
      USING ERRCODE = 'FA775', DETAIL = SQLERRM;
  END;
  RETURN app.return_tax_values(current);
END;
$$;

-- Padrões por filial, agora com a natureza da operação que vai na nota de cada tipo (pelo CFOP de
-- dentro do estado) e se ela veio do cadastro.
DROP FUNCTION app.return_tax_settings();
CREATE FUNCTION app.return_tax_settings()
RETURNS TABLE (branch_id uuid, branch_name text, settings jsonb, customized boolean, can_manage boolean,
               return_operation text, return_registered boolean, transfer_operation text, transfer_registered boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, app.return_tax_values(t), app.return_tax_values(t) <> app.return_tax_defaults(),
         app.has_permission('fiscal.manage', b.id),
         r.name, r.operation_id IS NOT NULL, x.name, x.operation_id IS NOT NULL
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
    LEFT JOIN public.purchase_return_tax_setting t ON t.branch_id = b.id AND t.deleted_at IS NULL
    CROSS JOIN LATERAL app.nfe_operation(c.economic_group_id, app.return_tax_values(t) ->> 'cfop_internal',
                                         'purchase_return', 'DEVOLUCAO DE COMPRA', 4) r
    CROSS JOIN LATERAL app.nfe_operation(c.economic_group_id, app.return_tax_values(t) ->> 'transfer_cfop_internal',
                                         'transfer', 'TRANSFERENCIA DE MERCADORIA', 1) x
   WHERE c.economic_group_id = app.current_user_group() AND b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.manage', b.id))
   ORDER BY b.name, b.id
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.return_tax_settings() TO farmaerp_app;
