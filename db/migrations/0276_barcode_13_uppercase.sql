-- Up Migration

-- Pedido de 17/12:
--   1. Código de barras do produto com 13 dígitos: só números; menos de 13 é completado com zeros à
--      esquerda, mais de 13 perde os dígitos da esquerda. Vale para todo caminho (tela, planilha,
--      nota de entrada, Catálogo), porque a regra está no gatilho de product_barcode. O código cortado
--      que deixa de ser um GTIN válido (caixa DUN-14, por exemplo) fica como interno: código interno
--      não vai para a nota fiscal, então a Sefaz não rejeita a venda pelo dígito verificador.
--      Toda busca por código de barras normaliza o que foi lido antes de comparar.
--   2. Texto digitado por pessoas em cadastros e lançamentos é gravado em maiúscula (gatilho
--      a_uppercase_text). Ficam de fora os campos técnicos: e-mail, senha e resumos, chaves, XML,
--      situações internas, mensagens do sistema e endereços de arquivo. Os cadastros que já existem
--      são convertidos; o histórico (vendas, movimentações, eventos) não é reescrito.

CREATE FUNCTION app.normalize_barcode(p_code text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT CASE
           WHEN c ~ '^[0-9]+$' AND pg_catalog.length(c) > 13 THEN pg_catalog.right(c, 13)
           WHEN c ~ '^[0-9]+$' THEN pg_catalog.lpad(c, 13, '0')
           ELSE c
         END
    FROM (SELECT pg_catalog.btrim(p_code) AS c) AS trimmed
$$;
REVOKE ALL ON FUNCTION app.normalize_barcode(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.normalize_barcode(text) TO farmaerp_app;

CREATE FUNCTION app.normalize_product_barcode() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  given text := pg_catalog.btrim(NEW.code);
BEGIN
  NEW.code := app.normalize_barcode(NEW.code);
  IF NEW.code IS NULL OR NEW.code !~ '^[0-9]{13}$' THEN
    RAISE EXCEPTION 'O código de barras precisa ter só números, com até 13 dígitos.'
      USING ERRCODE = 'FA358', DETAIL = pg_catalog.format('product %s.', NEW.product_id);
  END IF;
  -- Cortado e sem dígito verificador válido: passa a interno (não vai para a nota fiscal).
  IF pg_catalog.length(given) > 13 AND NOT NEW.is_internal AND NOT app.is_valid_gtin(NEW.code) THEN
    NEW.is_internal := true;
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION app.normalize_product_barcode() FROM PUBLIC;

CREATE TRIGGER a_normalize_code BEFORE INSERT ON product_barcode
  FOR EACH ROW EXECUTE FUNCTION app.normalize_product_barcode();

-- Cadastros atuais (só os ativos, com código só de números e tamanho diferente de 13). O código é
-- imutável para a aplicação; aqui, e só aqui, ele é reescrito. Se o código novo já existir no grupo:
-- no mesmo produto, este sai (exclusão lógica); em outro produto, este sai se o produto tiver outro
-- código, senão recebe um código interno montado com o código do produto.
ALTER TABLE product_barcode DISABLE TRIGGER block_immutable_columns;
DO $$
DECLARE
  row record;
  target text;
  clash record;
  other uuid;
  attempt integer;
  changed integer := 0;
  removed integer := 0;
  replaced integer := 0;
BEGIN
  FOR row IN
    SELECT b.*, p.code AS product_code FROM public.product_barcode b
      JOIN public.product p ON p.id = b.product_id
     WHERE b.deleted_at IS NULL AND b.code ~ '^[0-9]+$' AND pg_catalog.length(b.code) <> 13
     ORDER BY b.created_at, b.id
  LOOP
    target := app.normalize_barcode(row.code);
    SELECT x.id, x.product_id INTO clash FROM public.product_barcode x
     WHERE x.economic_group_id = row.economic_group_id AND x.code = target AND x.deleted_at IS NULL AND x.id <> row.id;
    IF NOT FOUND THEN
      UPDATE public.product_barcode b
         SET code = target, is_internal = b.is_internal OR NOT app.is_valid_gtin(target)
       WHERE b.id = row.id;
      changed := changed + 1;
      RAISE NOTICE 'Código de barras % passou a % (produto %).', row.code, target, row.product_code;
      CONTINUE;
    END IF;
    other := NULL;
    IF clash.product_id = row.product_id THEN
      other := clash.id;
    ELSE
      SELECT x.id INTO other FROM public.product_barcode x
       WHERE x.product_id = row.product_id AND x.deleted_at IS NULL AND x.id <> row.id AND x.scan_enabled
       ORDER BY x.created_at, x.id LIMIT 1;
    END IF;
    IF other IS NOT NULL THEN
      UPDATE public.product_barcode b SET deleted_at = pg_catalog.now(), is_primary = false WHERE b.id = row.id;
      IF row.is_primary THEN
        UPDATE public.product_barcode b SET is_primary = true WHERE b.id = other;
      END IF;
      removed := removed + 1;
      RAISE NOTICE 'Código de barras % desativado: ao cortar ficaria igual a % (produto %).', row.code, target, row.product_code;
      CONTINUE;
    END IF;
    -- Único código do produto e o cortado já é de outro produto: código interno pelo código do produto.
    attempt := 0;
    LOOP
      target := pg_catalog.lpad(pg_catalog.right(row.product_code::text || CASE WHEN attempt = 0 THEN '' ELSE pg_catalog.lpad(attempt::text, 2, '0') END, 13), 13, '0');
      EXIT WHEN NOT EXISTS (
        SELECT 1 FROM public.product_barcode x
         WHERE x.economic_group_id = row.economic_group_id AND x.code = target AND x.deleted_at IS NULL AND x.id <> row.id);
      attempt := attempt + 1;
      IF attempt > 99 THEN
        RAISE EXCEPTION 'Sem código interno livre para o produto %.', row.product_code;
      END IF;
    END LOOP;
    UPDATE public.product_barcode b SET code = target, is_internal = true WHERE b.id = row.id;
    replaced := replaced + 1;
    RAISE NOTICE 'Código de barras % trocado pelo interno %: o cortado já é de outro produto (produto %).', row.code, target, row.product_code;
  END LOOP;
  RAISE NOTICE 'Códigos de barras: % ajustados para 13 dígitos, % desativados, % trocados por código interno.', changed, removed, replaced;
END;
$$;
-- As conferências adiadas (um código principal por produto) rodam agora: com elas pendentes, a
-- tabela não pode ser alterada.
SET CONSTRAINTS ALL IMMEDIATE;
SET CONSTRAINTS ALL DEFERRED;
ALTER TABLE product_barcode ENABLE TRIGGER block_immutable_columns;

-- Buscas por código de barras: o que foi lido ou digitado é normalizado antes de comparar.
CREATE OR REPLACE FUNCTION app.clone_product(p_product_id uuid, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.require_products_manage();
  v_source public.product;
  v_item public.catalog_product;
  v_new public.product;
  v_copy uuid;
  v_barcode text := NULLIF(pg_catalog.btrim(p_data ->> 'barcode'), '');
  v_internal boolean := COALESCE((p_data ->> 'barcodeIsInternal')::boolean, false);
  v_suffix integer := 0;
  v_reason text;
  v_can_price boolean := app.has_permission('products.price');
  v_can_rules boolean := app.has_permission('rules.manage');
  v_has_prices boolean;
  v_has_rules boolean;
BEGIN
  SELECT * INTO v_source FROM public.product p
   WHERE p.id = p_product_id AND p.economic_group_id = v_group AND p.deleted_at IS NULL;
  IF v_source.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('clone_product: product %s.', p_product_id);
  END IF;
  v_reason := pg_catalog.format('Clonado do produto %s', v_source.code);

  INSERT INTO public.product (
    economic_group_id, display_name, own_manufacturer, category_id, commission_group_id, pricing_group_id,
    price_family_id, uses_pmc, online_sale_blocked, fraction_quantity, own_ncm, own_cest, own_nbs, tax_origin, unit, kind,
    cloned_from_id
  ) VALUES (
    v_group, pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')), v_source.own_manufacturer, v_source.category_id,
    v_source.commission_group_id, v_source.pricing_group_id, v_source.price_family_id, v_source.uses_pmc,
    v_source.online_sale_blocked, v_source.fraction_quantity, v_source.own_ncm, v_source.own_cest, v_source.own_nbs,
    v_source.tax_origin, v_source.unit, v_source.kind, v_source.id
  ) RETURNING * INTO v_new;

  -- Catálogo: cópia própria do item, desvinculada (o item é um só por produto), sem o MS.
  SELECT * INTO v_item FROM public.catalog_product cp WHERE cp.id = v_source.catalog_product_id AND cp.deleted_at IS NULL;
  IF v_item.id IS NOT NULL THEN
    v_copy := app.catalog_copy_item(v_item.id, v_new.id, 'detached', NULL);
    UPDATE public.catalog_product SET ms_registration = NULL WHERE id = v_copy;
    -- PMC do Catálogo: a cópia nasce com todas as linhas na mesma hora, e aí a mais nova de cada
    -- estado e região deixaria de ser a que vale. Fica só a que vale na origem.
    UPDATE public.catalog_product_pmc SET deleted_at = pg_catalog.now()
     WHERE catalog_product_id = v_copy AND deleted_at IS NULL;
    INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value, factory_price)
    SELECT DISTINCT ON (cm.state, cm.pmc_region) v_copy, cm.state, cm.pmc_region, cm.value, cm.factory_price
      FROM public.catalog_product_pmc cm
     WHERE cm.catalog_product_id = v_item.id AND cm.deleted_at IS NULL
     ORDER BY cm.state, cm.pmc_region, cm.created_at DESC, cm.id DESC;
    PERFORM app.product_catalog_switch(v_new.id, v_copy);
  END IF;
  INSERT INTO public.product_catalog_event (
    economic_group_id, product_id, kind, source, catalog_product_id, previous_catalog_product_id, user_id
  ) VALUES (v_group, v_new.id, 'cloned', 'manual', v_copy, v_item.id, app.current_user_id());

  -- Código principal: o informado ou um interno com o código do produto novo.
  IF v_barcode IS NULL THEN
    v_internal := true;
    v_barcode := v_new.code::text;
    WHILE EXISTS (
      SELECT 1 FROM public.product_barcode b
       WHERE b.economic_group_id = v_group AND b.code = app.normalize_barcode(v_barcode) AND b.deleted_at IS NULL
    ) LOOP
      v_suffix := v_suffix + 1;
      v_barcode := v_new.code::text || pg_catalog.lpad(v_suffix::text, 2, '0');
    END LOOP;
  END IF;
  PERFORM app.insert_product_barcode(v_group, v_new.id, v_barcode, v_internal, true, true, true, NULL, NULL);

  -- Controle por lote de cada filial (as linhas nascem com o produto).
  UPDATE public.product_branch_status s
     SET tracks_batches = o.tracks_batches
    FROM public.product_branch_status o
   WHERE s.product_id = v_new.id AND s.deleted_at IS NULL
     AND o.product_id = v_source.id AND o.branch_id = s.branch_id AND o.deleted_at IS NULL
     AND o.tracks_batches IS DISTINCT FROM s.tracks_batches;

  -- Tributação própria (das notas importadas).
  INSERT INTO public.product_tax_rule (
    economic_group_id, product_id, tax_regime, state, cfop, origin, icms_cst, icms_csosn, icms_rate, pis_cst, pis_rate,
    cofins_cst, cofins_rate, benefit_code, source_emitted_at
  )
  SELECT v_group, v_new.id, t.tax_regime, t.state, t.cfop, t.origin, t.icms_cst, t.icms_csosn, t.icms_rate, t.pis_cst,
         t.pis_rate, t.cofins_cst, t.cofins_rate, t.benefit_code, t.source_emitted_at
    FROM public.product_tax_rule t
   WHERE t.product_id = v_source.id AND t.deleted_at IS NULL;

  -- Preços: o vigente de cada lugar (rede e filiais), sem o histórico.
  v_has_prices := EXISTS (SELECT 1 FROM public.product_price x WHERE x.product_id = v_source.id AND x.deleted_at IS NULL)
               OR EXISTS (SELECT 1 FROM public.product_pmc x WHERE x.product_id = v_source.id AND x.deleted_at IS NULL)
               OR EXISTS (SELECT 1 FROM public.product_pricing x
                           WHERE x.product_id = v_source.id AND x.deleted_at IS NULL AND x.margin_percent IS NOT NULL);
  IF v_can_price THEN
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
    SELECT v_group, v_new.id, cur.branch_id, cur.price, v_reason
      FROM (
        SELECT DISTINCT ON (pp.branch_id) pp.branch_id, pp.price
          FROM public.product_price pp
         WHERE pp.product_id = v_source.id AND pp.deleted_at IS NULL
         ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC
      ) cur
     WHERE cur.price IS NOT NULL
     ORDER BY cur.branch_id NULLS FIRST;

    -- PMC da loja: só onde ele vale na origem (mais novo que o do Catálogo no mesmo estado e região);
    -- no clone ele nasce depois da cópia do Catálogo e continua valendo.
    INSERT INTO public.product_pmc (economic_group_id, product_id, state, pmc_region, value, source)
    SELECT v_group, v_new.id, cur.state, cur.pmc_region, cur.value, cur.source
      FROM (
        SELECT DISTINCT ON (pm.state, pm.pmc_region) pm.state, pm.pmc_region, pm.value, pm.source, pm.created_at, pm.id
          FROM public.product_pmc pm
         WHERE pm.product_id = v_source.id AND pm.deleted_at IS NULL
         ORDER BY pm.state, pm.pmc_region, pm.created_at DESC, pm.id DESC
      ) cur
     WHERE NOT EXISTS (
       SELECT 1 FROM public.catalog_product_pmc cm
        WHERE cm.catalog_product_id = v_item.id AND cm.deleted_at IS NULL
          AND cm.state = cur.state AND cm.pmc_region IS NOT DISTINCT FROM cur.pmc_region
          AND (cm.created_at, cm.id) > (cur.created_at, cur.id)
     );

    -- A margem, sem o custo de referência (o clone ainda não tem custo).
    INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reason, user_id)
    SELECT v_group, v_new.id, cur.branch_id, cur.margin_percent, v_reason, app.current_user_id()
      FROM (
        SELECT DISTINCT ON (pr.branch_id) pr.branch_id, pr.margin_percent
          FROM public.product_pricing pr
         WHERE pr.product_id = v_source.id AND pr.deleted_at IS NULL
         ORDER BY pr.branch_id, pr.created_at DESC, pr.id DESC
      ) cur
     WHERE cur.margin_percent IS NOT NULL;
  END IF;

  -- Regras e descontos do próprio produto, em vigor ou agendados.
  v_has_rules := EXISTS (SELECT 1 FROM public.product_rule r
                          WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
                            AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now()))
              OR EXISTS (SELECT 1 FROM public.discount_rule d
                          WHERE d.product_id = v_source.id AND d.level = 'product' AND d.deleted_at IS NULL AND d.kind <> 'coupon'
                            AND (d.valid_to IS NULL OR d.valid_to > pg_catalog.now()));
  IF v_can_rules THEN
    INSERT INTO public.product_rule (
      economic_group_id, rule_type_id, level, product_id, branch_id, value, priority, valid_from, valid_to, reason
    )
    SELECT v_group, r.rule_type_id, 'product', v_new.id, r.branch_id, r.value, r.priority, r.valid_from, r.valid_to,
           COALESCE(r.reason, v_reason)
      FROM public.product_rule r
     WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
       AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now());

    INSERT INTO public.discount_rule (
      economic_group_id, branch_id, name, kind, level, product_id, percent, buy_quantity, pay_quantity, min_quantity,
      payment_method, customer_group_id, agreement_id, min_total, coupon, stacking, valid_from, valid_to, reason, promo_price
    )
    SELECT v_group, d.branch_id, d.name, d.kind, 'product', v_new.id, d.percent, d.buy_quantity, d.pay_quantity,
           d.min_quantity, d.payment_method, d.customer_group_id, d.agreement_id, d.min_total, d.coupon, d.stacking,
           d.valid_from, d.valid_to, COALESCE(d.reason, v_reason), d.promo_price
      FROM public.discount_rule d
     WHERE d.product_id = v_source.id AND d.level = 'product' AND d.deleted_at IS NULL AND d.kind <> 'coupon'
       AND (d.valid_to IS NULL OR d.valid_to > pg_catalog.now());
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_new.id, 'code', v_new.code, 'barcode', app.normalize_barcode(v_barcode), 'barcodeInternal', v_internal,
    'pricesSkipped', v_has_prices AND NOT v_can_price,
    'rulesSkipped', v_has_rules AND NOT v_can_rules);
END;
$function$;

CREATE OR REPLACE FUNCTION app.match_purchase_item(p_item_id uuid)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  item public.purchase_invoice_item;
  invoice public.purchase_invoice;
  relation public.product_supplier;
  found_barcode public.product_barcode;
  relation_id uuid;
BEGIN
  SELECT * INTO item FROM public.purchase_invoice_item it WHERE it.id = p_item_id AND it.product_id IS NULL;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  SELECT * INTO invoice FROM public.purchase_invoice i WHERE i.id = item.invoice_id;

  SELECT ps.* INTO relation FROM public.product_supplier ps
    JOIN public.product p ON p.id = ps.product_id AND p.deleted_at IS NULL
   WHERE ps.supplier_id = invoice.supplier_id AND ps.supplier_code = item.supplier_code AND ps.deleted_at IS NULL;
  IF FOUND THEN
    UPDATE public.purchase_invoice_item
       SET product_id = relation.product_id, product_supplier_id = relation.id, match_source = 'supplier_code'
     WHERE id = item.id;
    RETURN true;
  END IF;

  -- Só o cEAN: o fracionamento do código de barras é da unidade comercial da nota.
  IF item.barcode IS NULL OR NOT app.is_valid_gtin(item.barcode) THEN
    RETURN false;
  END IF;
  SELECT b.* INTO found_barcode FROM public.product_barcode b
    JOIN public.product p ON p.id = b.product_id AND p.deleted_at IS NULL
   WHERE b.economic_group_id = item.economic_group_id AND b.code = app.normalize_barcode(item.barcode) AND b.deleted_at IS NULL;
  IF NOT FOUND THEN
    RETURN false;
  END IF;
  -- Um código ativo do fornecedor apontando para produto encerrado bloqueia a relação nova: espera a conferência.
  IF EXISTS (
    SELECT 1 FROM public.product_supplier ps
     WHERE ps.supplier_id = invoice.supplier_id AND ps.supplier_code = item.supplier_code AND ps.deleted_at IS NULL
  ) THEN
    RETURN false;
  END IF;
  INSERT INTO public.product_supplier (economic_group_id, product_id, supplier_id, supplier_code)
  VALUES (item.economic_group_id, found_barcode.product_id, invoice.supplier_id, item.supplier_code)
  RETURNING id INTO relation_id;
  UPDATE public.purchase_invoice_item
     SET product_id = found_barcode.product_id, product_supplier_id = relation_id, barcode_id = found_barcode.id,
         match_source = 'barcode'
   WHERE id = item.id;
  RETURN true;
END;
$function$;

CREATE OR REPLACE FUNCTION app.flow_create_quote(p_branch_id uuid, p_order jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  quantity_format constant text := '^\d{1,9}(\.\d{1,3})?$';
  branch_row public.branch;
  group_id uuid;
  order_id text := p_order ->> 'id';
  existing public.quote;
  new_quote_id uuid := pg_catalog.uuidv7();
  next_number bigint;
  quote_at timestamptz := pg_catalog.now();
  expiry timestamptz;
  item jsonb;
  line integer := 0;
  found_product uuid;
  price numeric;
  line_gross numeric;
  line_discount numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  buyer uuid;
  buyer_phone text := app.clean_digits(p_order -> 'customer' ->> 'phone');
  lines jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT b.* INTO branch_row FROM public.branch b WHERE b.id = p_branch_id AND b.deleted_at IS NULL;
  SELECT c.economic_group_id INTO group_id FROM public.company c WHERE c.id = branch_row.company_id;
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Filial do pedido do Flow.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_order) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_order -> 'id') IS DISTINCT FROM 'string'
     OR (p_order ->> 'fulfillment') IS DISTINCT FROM 'pickup' AND (p_order ->> 'fulfillment') IS DISTINCT FROM 'delivery'
     OR (p_order ? 'prepaid' AND pg_catalog.jsonb_typeof(p_order -> 'prepaid') <> 'boolean')
     OR pg_catalog.jsonb_typeof(p_order -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_order -> 'items') NOT BETWEEN 1 AND 999 THEN
    RAISE EXCEPTION 'O pedido do Flow está inconsistente.'
      USING ERRCODE = 'FA662', DETAIL = 'Pedido fora do formato.';
  END IF;

  -- Só um por vez por filial: o número F do orçamento não repete.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('flow_quote:' || p_branch_id::text, 0));
  SELECT q.* INTO existing FROM public.quote q
   WHERE q.economic_group_id = group_id AND q.source = 'flow' AND q.external_id = order_id AND q.deleted_at IS NULL;
  IF existing.id IS NOT NULL THEN
    RETURN pg_catalog.jsonb_build_object('id', existing.id, 'code', existing.code, 'created', false);
  END IF;

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_order -> 'items') LOOP
    line := line + 1;
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'quantity') !~ quantity_format OR (item ->> 'quantity')::numeric <= 0
       OR (item ? 'unit_price' AND (item ->> 'unit_price') !~ money)
       OR (item ->> 'barcode' IS NULL AND item ->> 'product_code' IS NULL) THEN
      RAISE EXCEPTION 'O pedido do Flow está inconsistente.'
        USING ERRCODE = 'FA662', DETAIL = pg_catalog.format('Item %s fora do formato.', line);
    END IF;
    found_product := NULL;
    IF item ->> 'barcode' IS NOT NULL THEN
      SELECT pb.product_id INTO found_product FROM public.product_barcode pb JOIN public.product p ON p.id = pb.product_id
       WHERE p.economic_group_id = group_id AND pb.code = app.normalize_barcode(item ->> 'barcode') AND pb.deleted_at IS NULL AND p.deleted_at IS NULL
       ORDER BY pb.is_primary DESC, pb.id LIMIT 1;
    END IF;
    IF found_product IS NULL AND (item ->> 'product_code') ~ '^[1-9][0-9]{0,9}$' THEN
      SELECT p.id INTO found_product FROM public.product p
       WHERE p.economic_group_id = group_id AND p.code = (item ->> 'product_code')::bigint AND p.deleted_at IS NULL;
    END IF;
    IF found_product IS NULL OR NOT app.pdv_product_in_scope(found_product, p_branch_id) THEN
      RAISE EXCEPTION 'Um produto do pedido do Flow não é vendido nesta loja.'
        USING ERRCODE = 'FA663', DETAIL = pg_catalog.format('Item %s.', line);
    END IF;
    price := app.effective_price(found_product, p_branch_id);
    IF price IS NULL THEN
      RAISE EXCEPTION 'Um produto do pedido do Flow está sem preço nesta loja.'
        USING ERRCODE = 'FA664', DETAIL = pg_catalog.format('Item %s.', line);
    END IF;
    line_gross := pg_catalog.round((item ->> 'quantity')::numeric * price, 2);
    -- O preço combinado no Flow vale quando é menor que o da loja.
    line_discount := CASE WHEN item ? 'unit_price'
      THEN GREATEST(0, line_gross - pg_catalog.round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2))
      ELSE 0 END;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + line_discount;
    lines := lines || pg_catalog.jsonb_build_object(
      'line', line, 'product_id', found_product, 'quantity', (item ->> 'quantity')::numeric, 'unit_price', price,
      'discount', line_discount, 'total', line_gross - line_discount);
  END LOOP;


  -- Cliente pelo CPF/CNPJ; sem cadastro, entra com os dados do pedido.
  buyer := app.flow_order_customer(group_id, p_order -> 'customer');


  SELECT COALESCE(pg_catalog.max(q.number), 0) + 1 INTO next_number FROM public.quote q
   WHERE q.branch_id = p_branch_id AND q.source = 'flow' AND q.deleted_at IS NULL;
  expiry := (((quote_at AT TIME ZONE 'America/Sao_Paulo')::date + branch_row.quote_validity_days + 1)::timestamp)
            AT TIME ZONE 'America/Sao_Paulo';
  INSERT INTO public.quote (
    id, economic_group_id, branch_id, terminal_id, number, code, seller_id, customer_id, quoted_at, expires_at,
    subtotal, discount_total, total, source, external_id, fulfillment, delivery_address, prepaid, customer_note,
    contact_name, contact_phone
  ) VALUES (
    new_quote_id, group_id, p_branch_id, NULL, next_number, 'F' || pg_catalog.lpad(next_number::text, 6, '0'), NULL, buyer,
    quote_at, expiry, sum_gross, sum_discount, sum_gross - sum_discount, 'flow', order_id, p_order ->> 'fulfillment',
    CASE WHEN p_order ->> 'fulfillment' = 'delivery' THEN app.clean_text(p_order ->> 'delivery_address') END,
    COALESCE((p_order ->> 'prepaid')::boolean, false), app.clean_text(p_order ->> 'note'),
    app.clean_text(p_order -> 'customer' ->> 'name'),
    CASE WHEN buyer_phone ~ '^[0-9]{10,11}$' THEN buyer_phone END
  );
  INSERT INTO public.quote_item (economic_group_id, quote_id, line, product_id, quantity, unit_price, discount, total)
  SELECT group_id, new_quote_id, (value ->> 'line')::smallint, (value ->> 'product_id')::uuid, (value ->> 'quantity')::numeric,
         (value ->> 'unit_price')::numeric, (value ->> 'discount')::numeric, (value ->> 'total')::numeric
    FROM pg_catalog.jsonb_array_elements(lines);
  RETURN pg_catalog.jsonb_build_object('id', new_quote_id, 'code', 'F' || pg_catalog.lpad(next_number::text, 6, '0'), 'created', true);
END;
$function$;

CREATE OR REPLACE FUNCTION app.import_product(p_group_id uuid, p_item jsonb, p_emitted_at timestamp with time zone)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    SELECT 1 FROM public.product_barcode pb WHERE pb.economic_group_id = p_group_id AND pb.code = app.normalize_barcode(gtin) AND pb.deleted_at IS NULL
  ) THEN
    barcode := gtin;
  ELSE
    -- Só os números do código anterior (até 13). Sem números, ou já usado: o código do produto novo,
    -- com um sufixo se também já existir.
    barcode := pg_catalog.right(pg_catalog.regexp_replace(legacy, '[^0-9]', '', 'g'), 13);
    internal := true;
    IF barcode = '' OR EXISTS (
      SELECT 1 FROM public.product_barcode pb WHERE pb.economic_group_id = p_group_id AND pb.code = app.normalize_barcode(barcode) AND pb.deleted_at IS NULL
    ) THEN
      SELECT p.code::text INTO barcode FROM public.product p WHERE p.id = found_id;
      FOR suffix IN 1 .. 99 LOOP
        EXIT WHEN NOT EXISTS (
          SELECT 1 FROM public.product_barcode pb
           WHERE pb.economic_group_id = p_group_id AND pb.code = app.normalize_barcode(barcode) AND pb.deleted_at IS NULL);
        SELECT p.code::text || pg_catalog.lpad(suffix::text, 2, '0') INTO barcode FROM public.product p WHERE p.id = found_id;
      END LOOP;
    END IF;
  END IF;
  PERFORM app.insert_product_barcode(p_group_id, found_id, barcode, internal, true, true, true, NULL, NULL);
  IF price > 0 THEN
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
    VALUES (p_group_id, found_id, NULL, price, 'Importado da nota');
  END IF;
  RETURN found_id;
END;
$function$;

CREATE OR REPLACE FUNCTION app.import_purchase_product(p_group_id uuid, p_supplier_id uuid, p_item jsonb, OUT out_product_id uuid, OUT out_fraction numeric)
 RETURNS record
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_code text := app.import_text(p_item ->> 'code', 60);
  v_gtin text;
  v_candidate text;
  v_link_id uuid;
  v_barcode_id uuid;
BEGIN
  IF p_supplier_id IS NOT NULL AND v_code IS NOT NULL THEN
    SELECT ps.id, ps.product_id INTO v_link_id, out_product_id FROM public.product_supplier ps
      JOIN public.product p ON p.id = ps.product_id AND p.deleted_at IS NULL
     WHERE ps.supplier_id = p_supplier_id AND ps.supplier_code = v_code AND ps.deleted_at IS NULL;
  END IF;
  IF out_product_id IS NULL THEN
    FOREACH v_candidate IN ARRAY ARRAY[NULLIF(p_item ->> 'gtin', ''), NULLIF(p_item ->> 'tax_gtin', '')] LOOP
      CONTINUE WHEN v_candidate IS NULL OR NOT app.is_valid_gtin(v_candidate);
      v_gtin := COALESCE(v_gtin, v_candidate);
      SELECT pb.id, pb.product_id INTO v_barcode_id, out_product_id FROM public.product_barcode pb
        JOIN public.product p ON p.id = pb.product_id AND p.deleted_at IS NULL
       WHERE pb.economic_group_id = p_group_id AND pb.code = app.normalize_barcode(v_candidate) AND pb.deleted_at IS NULL
       LIMIT 1;
      EXIT WHEN out_product_id IS NOT NULL;
    END LOOP;
  END IF;
  -- Produto que o cliente não tem: o item fica de fora (os produtos nascem das NFC-e).
  IF out_product_id IS NULL THEN
    RETURN;
  END IF;
  IF p_supplier_id IS NOT NULL AND v_code IS NOT NULL AND v_link_id IS NULL THEN
    INSERT INTO public.product_supplier (economic_group_id, product_id, supplier_id, supplier_code)
    VALUES (p_group_id, out_product_id, p_supplier_id, v_code)
    ON CONFLICT DO NOTHING;
  END IF;
  out_fraction := COALESCE(app.effective_fraction(out_product_id, v_barcode_id, v_link_id), 1);
END;
$function$;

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

  -- Markup sobre o custo vira margem sobre o preço; sem markup, a margem que o preço dá sobre o custo.
  -- Markup negativo (venda abaixo do custo) fica com margem zero: o cadastro não guarda margem negativa.
  IF v_markup IS NOT NULL THEN
    v_margin := GREATEST(pg_catalog.round(v_markup / (100 + v_markup) * 100, 2), 0);
    IF v_price IS NULL AND v_cost > 0 THEN
      v_price := pg_catalog.round(v_cost * (1 + v_markup / 100), 2);
    END IF;
  ELSIF v_cost > 0 AND v_price >= v_cost THEN
    v_margin := pg_catalog.round((v_price - v_cost) / v_price * 100, 2);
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

CREATE OR REPLACE FUNCTION app.import_promotion_row(p_group uuid, p_branch uuid, p_row jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_barcode text := pg_catalog.btrim(COALESCE(p_row ->> 'barcode', ''));
  v_product public.product;
  v_price numeric;
  v_start date;
  v_end date;
  v_from timestamptz;
  v_to timestamptz;
  v_current numeric;
  v_same uuid;
  v_others integer;
BEGIN
  IF v_barcode <> '' THEN
    SELECT p.* INTO v_product
      FROM public.product p
     WHERE p.economic_group_id = p_group AND p.deleted_at IS NULL
       AND EXISTS (
         SELECT 1 FROM public.product_barcode b
          WHERE b.product_id = p.id AND b.code = app.normalize_barcode(v_barcode) AND b.deleted_at IS NULL
       )
     ORDER BY p.code
     LIMIT 1;
  END IF;
  IF v_product.id IS NULL THEN
    RAISE EXCEPTION 'Nenhum produto com este código de barras.' USING ERRCODE = 'FA563';
  END IF;
  v_price := app.import_number(p_row ->> 'price', 'vlr_promocao', 2);
  IF v_price IS NULL OR v_price <= 0 THEN
    RAISE EXCEPTION 'O valor da promoção precisa ser maior que zero.' USING ERRCODE = 'FA567';
  END IF;
  v_start := app.import_date(p_row ->> 'start', 'data_inicio');
  v_end := app.import_date(p_row ->> 'end', 'data_final');
  IF v_end < v_start THEN
    RAISE EXCEPTION 'A data final é anterior à data inicial.' USING ERRCODE = 'FA565';
  END IF;
  -- Começa às 00:00 do dia inicial e vale até o fim do dia final, no horário de Brasília.
  v_from := v_start::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to := (v_end + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  IF v_to <= pg_catalog.now() THEN
    RAISE EXCEPTION 'A promoção já terminou.' USING ERRCODE = 'FA566';
  END IF;

  v_current := CASE WHEN p_branch IS NULL THEN app.network_price(v_product.id)
                    ELSE app.effective_price_at(v_product.id, p_branch, pg_catalog.now()) END;

  -- Promoções importadas do mesmo produto e da mesma abrangência com período que se cruza.
  SELECT pg_catalog.min(r.id::text) FILTER (WHERE r.promo_price = v_price AND r.valid_from = v_from AND r.valid_to = v_to)::uuid,
         pg_catalog.count(*) FILTER (WHERE NOT (r.promo_price = v_price AND r.valid_from = v_from AND r.valid_to = v_to))
    INTO v_same, v_others
    FROM public.discount_rule r
   WHERE r.economic_group_id = p_group AND r.product_id = v_product.id AND r.branch_id IS NOT DISTINCT FROM p_branch
     AND r.kind = 'promotion' AND r.promo_price IS NOT NULL AND r.deleted_at IS NULL
     AND r.valid_from < v_to AND r.valid_to > v_from;
  IF v_same IS NOT NULL AND v_others = 0 THEN
    RETURN pg_catalog.jsonb_build_object('action', 'unchanged', 'no_discount', v_current IS NOT NULL AND v_price >= v_current);
  END IF;

  UPDATE public.discount_rule r SET deleted_at = pg_catalog.clock_timestamp()
   WHERE r.economic_group_id = p_group AND r.product_id = v_product.id AND r.branch_id IS NOT DISTINCT FROM p_branch
     AND r.kind = 'promotion' AND r.promo_price IS NOT NULL AND r.deleted_at IS NULL
     AND r.valid_from < v_to AND r.valid_to > v_from;

  INSERT INTO public.discount_rule (
    economic_group_id, branch_id, name, kind, level, product_id, promo_price, stacking, valid_from, valid_to, reason
  ) VALUES (
    p_group, p_branch, pg_catalog.left('Promoção ' || v_product.display_name, 80), 'promotion', 'product', v_product.id,
    v_price, 'exclusive', v_from, v_to, 'Importada da planilha de promoções.'
  );
  RETURN pg_catalog.jsonb_build_object(
    'action', CASE WHEN v_others > 0 OR v_same IS NOT NULL THEN 'replaced' ELSE 'created' END,
    'no_discount', v_current IS NOT NULL AND v_price >= v_current
  );
END;
$function$;

CREATE OR REPLACE FUNCTION app.search_products(p_query text, p_limit integer DEFAULT 50, p_show_inactive boolean DEFAULT false, p_kind text DEFAULT NULL::text, p_curve text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, code bigint, display_name text, catalog_product_id uuid, active_ingredient text, manufacturer text, primary_barcode text, online_sale_blocked boolean, all_inactive boolean, kind text, department text, category text, subcategory text, price_family text, pricing_group text, commission_group text, stock numeric, curves jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw,
           app.has_permission_anywhere('stock.view') AS sees_stock
  )
  SELECT p.id, p.code, p.display_name, p.catalog_product_id, cp.active_ingredient,
         COALESCE(m.name, p.own_manufacturer), b.code, p.online_sale_blocked, visibility.all_inactive, p.kind,
         tree.department, tree.category, tree.subcategory,
         (SELECT g.name FROM public.product_group g WHERE g.id = p.price_family_id),
         (SELECT g.name FROM public.product_group g WHERE g.id = p.pricing_group_id),
         (SELECT g.name FROM public.product_group g WHERE g.id = p.commission_group_id),
         -- O saldo respeita as filiais que a pessoa vê (a política da tabela de saldos).
         CASE WHEN input.sees_stock THEN COALESCE((
           SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
            WHERE sb.product_id = p.id AND sb.deleted_at IS NULL
         ), 0) END,
         -- A curva ABC em cada filial que a pessoa vê (a política da tabela da curva).
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch', br.name, 'curve', a.curve) ORDER BY br.name, br.id)
             FROM public.product_abc a
             JOIN public.branch br ON br.id = a.branch_id
            WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
         ), '[]'::jsonb)
    FROM public.product p
   CROSS JOIN input
   CROSS JOIN LATERAL (
     -- bool_and é vazio sem linhas: quem não enxerga nenhuma filial continua vendo o produto.
     SELECT COALESCE(pg_catalog.bool_and(s.status = 'inactive'), false) AS all_inactive
       FROM public.product_branch_status s
      WHERE s.product_id = p.id AND s.deleted_at IS NULL
   ) AS visibility
   -- A categoria do produto pode ser de qualquer nível: sobe até o departamento.
   LEFT JOIN LATERAL (
     SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
            CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
            CASE c.level WHEN 3 THEN c.name END AS subcategory
       FROM public.product_category c
       LEFT JOIN public.product_category up ON up.id = c.parent_id
       LEFT JOIN public.product_category top ON top.id = up.parent_id
      WHERE c.id = p.category_id
   ) AS tree ON true
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN public.product_barcode b ON b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL
   WHERE p.deleted_at IS NULL
     AND (COALESCE(p_show_inactive, false) OR NOT visibility.all_inactive)
     AND (p_kind IS NULL OR p.kind = p_kind)
     AND (
       p_curve IS NULL
       OR (p_curve = 'none' AND NOT EXISTS (
         SELECT 1 FROM public.product_abc a
          WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
       ))
       OR EXISTS (
         SELECT 1 FROM public.product_abc a
          WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve = p_curve
       )
     )
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = app.normalize_barcode(input.raw) AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, p.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$function$;

CREATE OR REPLACE FUNCTION app.product_average_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL::text, p_only_affected boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  win record;
  cut record;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  SELECT * INTO days FROM app.working_days_detail(p_branch_id, win.first_day, win.last_day, win.calendar);

  WITH decided AS (
    SELECT m.*, p.code, p.display_name AS name, p.search_text
      FROM app.product_average_rows(p_branch_id, win.first_day, win.last_day, win.calendar,
                                    cut.sensitivity, cut.floor_quantity, cut.min_sales) m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
  ), listed AS (
    SELECT d.* FROM decided d
     WHERE (NOT COALESCE(p_only_affected, false) OR d.atypical_sales > 0 OR d.zero_days > 0)
       AND (search IS NULL
            OR d.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR d.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = d.product_id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(search)))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', win.period_days, 'periodFrom', win.first_day, 'periodTo', win.last_day,
    'workingDays', days.total, 'fullDays', days.full_days, 'halfDays', days.half_days, 'closedDays', days.closed_days,
    'cut', pg_catalog.jsonb_build_object('sensitivity', cut.sensitivity, 'floor', cut.floor_quantity, 'minSales', cut.min_sales),
    'total', (SELECT pg_catalog.count(*) FROM decided),
    'withAtypical', (SELECT pg_catalog.count(*) FROM decided d WHERE d.atypical_sales > 0),
    'withZeroDays', (SELECT pg_catalog.count(*) FROM decided d WHERE d.zero_days > 0),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'quantity', t.quantity, 'salesCount', t.sales_count,
               'typical', t.typical, 'limit', t.limit_quantity, 'atypicalSales', t.atypical_sales, 'atypicalQuantity', t.atypical_quantity,
               'zeroDays', t.zero_days, 'zeroCalendarDays', t.zero_calendar_days,
               'averageToday', t.average_today, 'averageClean', t.average_clean, 'averageAvailable', t.average_available)
             ORDER BY t.average_today DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average_today DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.product_abc_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL::text, p_only_changed boolean DEFAULT false)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  calendar public.branch_calendar := app.branch_calendar_of(p_branch_id);
  mins numeric[];
  period integer;
  last_day date := app.local_today() - 1;
  first_day date;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
  win record;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  period := win.period_days; first_day := win.first_day; last_day := win.last_day; calendar := win.calendar;
  mins := app.product_abc_mins(p_data);

  SELECT * INTO days FROM app.working_days_detail(p_branch_id, first_day, last_day, calendar);

  WITH sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, first_day, last_day) q
  ), current AS (
    SELECT a.product_id, a.curve FROM public.product_abc a
     WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
  ), measured AS (
    SELECT COALESCE(s.product_id, c.product_id) AS product_id, c.curve AS current_curve, COALESCE(s.quantity, 0) AS quantity,
           CASE WHEN days.total > 0 THEN pg_catalog.round(COALESCE(s.quantity, 0) / days.total * 30, 4) ELSE 0 END AS average
      FROM sold s FULL JOIN current c ON c.product_id = s.product_id
  ), decided AS (
    SELECT m.product_id, m.current_curve, m.quantity, m.average, p.code, p.display_name AS name, p.search_text, cat.name AS category,
           r.id IS NOT NULL AS category_rule,
           COALESCE(r.a_min, mins[1]) AS a_min, COALESCE(r.b_min, mins[2]) AS b_min,
           COALESCE(r.c_min, mins[3]) AS c_min, COALESCE(r.d_min, mins[4]) AS d_min,
           CASE WHEN m.average >= COALESCE(r.a_min, mins[1]) THEN 'A'
                WHEN m.average >= COALESCE(r.b_min, mins[2]) THEN 'B'
                WHEN m.average >= COALESCE(r.c_min, mins[3]) THEN 'C'
                WHEN m.average >= COALESCE(r.d_min, mins[4]) THEN 'D' END AS simulated_curve
      FROM measured m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_category cat ON cat.id = p.category_id
      LEFT JOIN public.product_abc_category_rule r
        ON r.branch_id = p_branch_id AND r.category_id = p.category_id AND r.deleted_at IS NULL
  ), listed AS (
    SELECT d.* FROM decided d
     WHERE (NOT COALESCE(p_only_changed, false) OR d.current_curve IS DISTINCT FROM d.simulated_curve)
       AND (search IS NULL
            OR d.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR d.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = d.product_id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(search)))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', period, 'periodFrom', first_day, 'periodTo', last_day,
    'workingDays', days.total, 'fullDays', days.full_days, 'halfDays', days.half_days, 'closedDays', days.closed_days,
    'mins', pg_catalog.jsonb_build_object('aMin', mins[1], 'bMin', mins[2], 'cMin', mins[3], 'dMin', mins[4]),
    'total', (SELECT pg_catalog.count(*) FROM decided),
    'changed', (SELECT pg_catalog.count(*) FROM decided d WHERE d.current_curve IS DISTINCT FROM d.simulated_curve),
    'current', (SELECT pg_catalog.jsonb_build_object(
        'A', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'A'), 'B', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'B'),
        'C', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'C'), 'D', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'D'),
        'none', pg_catalog.count(*) FILTER (WHERE d.current_curve IS NULL)) FROM decided d),
    'simulated', (SELECT pg_catalog.jsonb_build_object(
        'A', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'A'), 'B', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'B'),
        'C', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'C'), 'D', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'D'),
        'none', pg_catalog.count(*) FILTER (WHERE d.simulated_curve IS NULL)) FROM decided d),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'category', t.category, 'quantity', t.quantity,
               'average', t.average, 'currentCurve', t.current_curve, 'simulatedCurve', t.simulated_curve,
               'categoryRule', t.category_rule, 'aMin', t.a_min, 'bMin', t.b_min, 'cMin', t.c_min, 'dMin', t.d_min)
             ORDER BY t.average DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.purchase_suggestion(p_branch_id uuid, p_supplier_id uuid DEFAULT NULL::uuid, p_without_supplier boolean DEFAULT false, p_search text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  group_id uuid := app.current_user_group();
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  sees_customers boolean;
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.suggest', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest.';
  END IF;
  sees_customers := app.sees_request_customers(p_branch_id);

  WITH asked AS (
    SELECT r.product_id,
           COALESCE(pg_catalog.sum(r.quantity) FILTER (WHERE r.kind = 'customer_order'), 0) AS requested,
           pg_catalog.count(*) FILTER (WHERE r.kind = 'customer_order') AS customer_orders,
           pg_catalog.count(*) FILTER (WHERE r.kind = 'note') AS notes,
           pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', r.id, 'kind', r.kind, 'quantity', r.quantity, 'customerName', CASE WHEN sees_customers THEN c.name END,
             'note', r.note, 'requestedBy', u.name, 'createdAt', r.created_at)
             ORDER BY r.kind, r.created_at, r.id) AS requests
      FROM public.purchase_request r
      LEFT JOIN public.customer c ON c.id = r.customer_id
      LEFT JOIN public.user_account u ON u.id = r.requested_by
     WHERE r.branch_id = p_branch_id AND r.deleted_at IS NULL AND r.status = 'open'
     GROUP BY r.product_id
  ), picked AS (
    SELECT l.product_id FROM public.product_stock_level l
     WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL
    UNION
    SELECT a.product_id FROM asked a
  ), level AS (
    SELECT p.id AS product_id, l.minimum, l.maximum, COALESCE(l.locked, false) AS locked, p.code, p.display_name AS name,
           p.search_text, p.fraction_quantity,
           (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
             WHERE sb.branch_id = p_branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL) AS stock,
           way.incoming, way.ordered,
           (SELECT COALESCE(pg_catalog.sum(oi.quantity), 0)
              FROM public.purchase_order_item oi
              JOIN public.purchase_order o ON o.id = oi.order_id AND o.deleted_at IS NULL AND o.status = 'draft'
             WHERE oi.product_id = p.id AND oi.branch_id = p_branch_id AND oi.deleted_at IS NULL) AS drafted,
           COALESCE(a.requested, 0) AS requested, COALESCE(a.customer_orders, 0) AS customer_orders, COALESCE(a.notes, 0) AS notes,
           COALESCE(a.requests, '[]'::jsonb) AS requests,
           -- Entra na conta do mínimo e máximo: tem os dois gravados e está ativo na filial.
           l.minimum IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.product_branch_status s
                                                  WHERE s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
                                                    AND s.status <> 'active') AS counted
      FROM picked k
      JOIN public.product p ON p.id = k.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_stock_level l ON l.product_id = p.id AND l.branch_id = p_branch_id AND l.deleted_at IS NULL
                                            AND l.minimum IS NOT NULL
      LEFT JOIN asked a ON a.product_id = p.id
     CROSS JOIN LATERAL app.purchase_incoming(p_branch_id, p.id) way
  ), measured AS (
    SELECT l.*, l.stock + l.incoming AS available,
           CASE WHEN l.counted AND l.stock + l.incoming <= l.minimum AND l.maximum - (l.stock + l.incoming) > 0
                THEN l.maximum - (l.stock + l.incoming) ELSE 0 END AS base_needed
      FROM level l
  ), due AS (
    SELECT m.*, m.base_needed + m.requested AS needed
      FROM measured m
     WHERE m.base_needed + m.requested > 0 OR m.notes > 0
  ), bought AS (
    SELECT d.*, last.supplier_id, last.supplier_name, last.supplier_code, last.entry_cost AS last_cost, last.created_at AS last_purchase_at,
           COALESCE(last.pack, d.fraction_quantity) AS pack,
           pa.curve,
           (SELECT b.code FROM public.product_barcode b
             WHERE b.product_id = d.product_id AND b.deleted_at IS NULL
             ORDER BY b.is_primary DESC, b.is_internal, b.created_at, b.id LIMIT 1) AS barcode
      FROM due d
      LEFT JOIN public.product_abc pa ON pa.branch_id = p_branch_id AND pa.product_id = d.product_id AND pa.deleted_at IS NULL
      LEFT JOIN LATERAL (
        SELECT i.supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, it.supplier_code, c.entry_cost, c.created_at,
               app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS pack
          FROM public.product_cost c
          JOIN public.purchase_invoice_item it ON it.id = c.purchase_invoice_item_id
          JOIN public.purchase_invoice i ON i.id = it.invoice_id
          JOIN public.supplier s ON s.id = i.supplier_id
         WHERE c.product_id = d.product_id AND c.branch_id = p_branch_id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
         ORDER BY c.created_at DESC, c.id DESC LIMIT 1
      ) last ON true
  ), sized AS (
    SELECT b.*, pg_catalog.ceil(b.needed / b.pack) AS packs, pg_catalog.ceil(b.needed / b.pack) * b.pack AS suggested
      FROM bought b
  ), priced AS (
    SELECT s.*, pg_catalog.round(s.suggested * s.last_cost, 2) AS total,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branchId', o.branch_id, 'branchName', o.branch_name, 'quantity', o.surplus)
                                         ORDER BY o.surplus DESC, o.branch_name)
               FROM (
                 SELECT ob.id AS branch_id, ob.name AS branch_name,
                        (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = ob.id AND sb.product_id = s.product_id AND sb.deleted_at IS NULL) - ol.maximum AS surplus
                   FROM public.product_stock_level ol
                   JOIN public.branch ob ON ob.id = ol.branch_id AND ob.deleted_at IS NULL
                  WHERE ol.product_id = s.product_id AND ol.branch_id <> p_branch_id AND ol.deleted_at IS NULL
                    AND ol.maximum IS NOT NULL AND ol.economic_group_id = group_id
                    AND app.has_permission('products.view', ol.branch_id)
               ) o WHERE o.surplus > 0), '[]'::jsonb) AS surplus
      FROM sized s
  ), filtered AS (
    SELECT p.* FROM priced p
     WHERE (p_supplier_id IS NULL OR p.supplier_id = p_supplier_id)
       AND (NOT COALESCE(p_without_supplier, false) OR p.supplier_id IS NULL)
       AND (search IS NULL
            OR p.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR p.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.product_id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(search)))
  ), buying AS (
    SELECT p.* FROM priced p WHERE p.needed > 0
  ), listed AS (
    SELECT f.* FROM filtered f WHERE f.needed > 0
  ), rows AS (
    SELECT t.needed > 0 AS buying, pg_catalog.jsonb_build_object(
             'id', t.product_id, 'code', t.code, 'name', t.name, 'barcode', t.barcode, 'curve', t.curve,
             'supplierId', t.supplier_id, 'supplierName', t.supplier_name, 'supplierCode', t.supplier_code,
             'stock', t.stock, 'incoming', t.incoming, 'ordered', t.ordered, 'drafted', t.drafted,
             'minimum', t.minimum, 'maximum', t.maximum, 'locked', t.locked,
             'baseNeeded', t.base_needed, 'requested', t.requested, 'customerOrders', t.customer_orders, 'notes', t.notes,
             'requests', t.requests,
             'needed', t.needed, 'pack', t.pack, 'packs', t.packs, 'suggested', t.suggested,
             'lastCost', t.last_cost, 'lastPurchaseAt', t.last_purchase_at, 'total', t.total, 'surplus', t.surplus) AS item,
           t.supplier_name, t.name, t.product_id
      FROM (
        (SELECT * FROM listed l ORDER BY l.supplier_name NULLS LAST, l.name, l.product_id LIMIT 1000)
        UNION ALL
        (SELECT * FROM filtered f WHERE f.needed = 0 ORDER BY f.name, f.product_id LIMIT 500)
      ) t
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM buying),
    'withoutSupplier', (SELECT pg_catalog.count(*) FROM buying p WHERE p.supplier_id IS NULL),
    'estimatedTotal', (SELECT COALESCE(pg_catalog.sum(p.total), 0) FROM buying p),
    'customerOrders', (SELECT COALESCE(pg_catalog.sum(a.customer_orders), 0) FROM asked a),
    'notes', (SELECT COALESCE(pg_catalog.sum(a.notes), 0) FROM asked a),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.supplier_id, 'name', g.supplier_name, 'products', g.products, 'total', g.total)
                                  ORDER BY g.supplier_name, g.supplier_id)
        FROM (SELECT p.supplier_id, p.supplier_name, pg_catalog.count(*) AS products, COALESCE(pg_catalog.sum(p.total), 0) AS total
                FROM buying p WHERE p.supplier_id IS NOT NULL GROUP BY p.supplier_id, p.supplier_name) g), '[]'::jsonb),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'listedTotal', (SELECT COALESCE(pg_catalog.sum(l.total), 0) FROM listed l),
    'products', COALESCE((SELECT pg_catalog.jsonb_agg(r.item ORDER BY r.supplier_name NULLS LAST, r.name, r.product_id)
                            FROM rows r WHERE r.buying), '[]'::jsonb),
    'noted', COALESCE((SELECT pg_catalog.jsonb_agg(r.item ORDER BY r.name, r.product_id)
                         FROM rows r WHERE NOT r.buying), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.discount_rule_page(p_filter jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
 SET jit TO 'off'
AS $function$
DECLARE
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_raw text := pg_catalog.btrim(COALESCE(f ->> 'query', ''));
  v_terms text[] := app.search_patterns(f ->> 'query');
  v_manufacturer text := app.discount_filter_pattern(f ->> 'manufacturer');
  v_grouping text := app.discount_filter_pattern(f ->> 'grouping');
  v_ncm text := pg_catalog.regexp_replace(COALESCE(f ->> 'ncm', ''), '\D', '', 'g');
  v_kind text := NULLIF(f ->> 'kind', '');
  v_stacking text := NULLIF(f ->> 'stacking', '');
  v_level text := NULLIF(f ->> 'level', '');
  v_branch text := NULLIF(f ->> 'branch', '');
  v_branch_id uuid;
  v_status text := COALESCE(NULLIF(f ->> 'status', ''), 'current');
  v_start_from timestamptz;
  v_start_to timestamptz;
  v_end_from timestamptz;
  v_end_to timestamptz;
  v_size integer;
  v_page integer;
  v_result jsonb;
BEGIN
  IF v_status NOT IN ('current', 'active', 'scheduled', 'expired', 'ended', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação do filtro de descontos inválida.';
  END IF;
  BEGIN
    IF v_branch IS NOT NULL AND v_branch <> 'network' THEN v_branch_id := v_branch::uuid; END IF;
    v_start_from := NULLIF(f ->> 'startFrom', '')::timestamptz;
    v_start_to := NULLIF(f ->> 'startTo', '')::timestamptz;
    v_end_from := NULLIF(f ->> 'endFrom', '')::timestamptz;
    v_end_to := NULLIF(f ->> 'endTo', '')::timestamptz;
    v_size := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'pageSize', '')::integer, 50), 1), 200);
    v_page := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'page', '')::integer, 1), 1), 100000);
  EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow OR invalid_datetime_format OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro de descontos inválido.';
  END;

  WITH base AS (
    SELECT r.id, r.name, r.kind, r.level, r.branch_id, b.name AS branch_name, r.percent, r.buy_quantity, r.pay_quantity,
           r.min_quantity, r.payment_method, cg.name AS customer_group_name, a.name AS agreement_name, r.min_total,
           r.coupon, r.stacking, r.valid_from, r.valid_to, r.deleted_at AS ended_at, r.reason, r.promo_price,
           CASE
             WHEN r.deleted_at IS NOT NULL THEN 'ended'
             WHEN r.valid_to IS NOT NULL AND r.valid_to <= pg_catalog.now() THEN 'expired'
             WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           COALESCE(p.display_name, g.name, rm.name, rtree.name) AS target_name,
           p.id AS product_id, p.code AS product_code, p.display_name AS product_name,
           p.search_text || ' ' || COALESCE(cp.search_text, '') AS product_search,
           bc.code AS barcode,
           COALESCE(pm.name, p.own_manufacturer, rm.name) AS manufacturer,
           COALESCE(cp.ncm, p.own_ncm) AS ncm,
           COALESCE(ptree.department, rtree.department) AS department,
           COALESCE(ptree.category, rtree.category) AS category,
           COALESCE(ptree.subcategory, rtree.subcategory) AS subcategory
      FROM public.discount_rule r
      LEFT JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.customer_group cg ON cg.id = r.customer_group_id
      LEFT JOIN public.agreement a ON a.id = r.agreement_id
      LEFT JOIN public.product p ON p.id = r.product_id
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer pm ON pm.id = cp.manufacturer_id
      LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
      LEFT JOIN public.product_group g ON g.id = r.product_group_id
      LEFT JOIN public.catalog_manufacturer rm ON rm.id = r.manufacturer_id
      -- A categoria (do produto ou do alvo) pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN LATERAL (
        SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = p.category_id
      ) AS ptree ON true
      LEFT JOIN LATERAL (
        SELECT c.name,
               CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = r.category_id
      ) AS rtree ON true
     WHERE r.economic_group_id = app.current_user_group()
       AND (app.has_permission('rules.view', r.branch_id) OR app.has_permission('rules.manage', r.branch_id))
  ), filtered AS (
    SELECT x.* FROM base x
     WHERE (v_status = 'all' OR x.status = v_status OR (v_status = 'current' AND x.status IN ('active', 'scheduled')))
       AND (v_kind IS NULL OR x.kind = v_kind)
       AND (v_stacking IS NULL OR x.stacking = v_stacking)
       AND (v_level IS NULL OR x.level = v_level)
       AND (v_branch IS NULL OR (v_branch = 'network' AND x.branch_id IS NULL) OR x.branch_id = v_branch_id)
       AND (v_start_from IS NULL OR x.valid_from >= v_start_from)
       AND (v_start_to IS NULL OR x.valid_from <= v_start_to)
       AND (v_end_from IS NULL OR x.valid_to >= v_end_from)
       AND (v_end_to IS NULL OR x.valid_to <= v_end_to)
       AND (v_manufacturer IS NULL OR app.normalize_search(x.manufacturer) LIKE v_manufacturer)
       AND (v_grouping IS NULL
            OR app.normalize_search(pg_catalog.concat_ws(' ', x.department, x.category, x.subcategory)) LIKE v_grouping)
       AND (v_ncm = '' OR x.ncm LIKE v_ncm || '%')
       AND (v_raw = ''
            OR app.normalize_search(x.name) LIKE ALL (v_terms)
            OR x.product_search LIKE ALL (v_terms)
            OR x.product_code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode e
                        WHERE e.product_id = x.product_id AND e.code = app.normalize_barcode(v_raw) AND e.deleted_at IS NULL))
  )
  SELECT pg_catalog.jsonb_build_object(
           'total', (SELECT pg_catalog.count(*) FROM filtered),
           'page', v_page,
           'page_size', v_size,
           'rows', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) - 'product_search' ORDER BY t.ended_at IS NOT NULL, t.valid_from DESC, t.id DESC)
               FROM (SELECT * FROM filtered x
                      ORDER BY x.ended_at IS NOT NULL, x.valid_from DESC, x.id DESC
                      LIMIT v_size OFFSET (v_page - 1) * v_size) t), '[]'::jsonb))
    INTO v_result;
  RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.find_product_id(p_lookup text)
 RETURNS uuid
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT p.id
    FROM public.product p
   WHERE p.deleted_at IS NULL
     AND p.economic_group_id = app.current_user_group()
     AND (
       p.code::text = pg_catalog.btrim(p_lookup)
       OR EXISTS (
         SELECT 1 FROM public.product_barcode b
          WHERE b.product_id = p.id AND b.code = app.normalize_barcode(pg_catalog.btrim(p_lookup)) AND b.deleted_at IS NULL
       )
     )
   ORDER BY p.code
   LIMIT 1
$function$;

CREATE OR REPLACE FUNCTION app.discount_product(p_lookup text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  SELECT pg_catalog.jsonb_build_object(
    'id', p.id, 'code', p.code, 'name', p.display_name,
    'barcode', (SELECT b.code FROM public.product_barcode b
                 WHERE b.product_id = p.id AND b.deleted_at IS NULL
                 ORDER BY (b.code = app.normalize_barcode(pg_catalog.btrim(p_lookup))) DESC, b.created_at, b.id LIMIT 1),
    'price', app.network_price(p.id)
  )
    FROM public.product p
   WHERE p.id = app.find_product_id(p_lookup)
$function$;

CREATE OR REPLACE FUNCTION app.stock_overview(p_query text DEFAULT NULL::text, p_branch_id uuid DEFAULT NULL::uuid, p_product_id uuid DEFAULT NULL::uuid, p_include_zero boolean DEFAULT false, p_limit integer DEFAULT 200)
 RETURNS TABLE(balance_id uuid, branch_id uuid, branch_name text, product_id uuid, product_code bigint, product_name text, batch_id uuid, batch_number text, expires_on date, ms_registration text, ms_original text, base_ms text, quantity numeric, is_expired boolean, days_to_expire integer, ms_diverges boolean, needs_batch boolean, batch_barcode text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw,
           app.local_today() AS today
  )
  SELECT sb.id, sb.branch_id, b.name, sb.product_id, p.code, p.display_name,
         sb.batch_id, pb.batch_number, pb.expires_on, pb.ms_registration, pb.ms_original,
         cp.ms_registration, sb.quantity,
         COALESCE(pb.expires_on < input.today, false),
         (pb.expires_on - input.today)::integer,
         pb.ms_registration IS DISTINCT FROM cp.ms_registration AND pb.id IS NOT NULL AND cp.ms_registration IS NOT NULL,
         sb.batch_id IS NULL AND sb.quantity <> 0 AND app.batch_required(sb.product_id, sb.branch_id),
         pb.barcode
    FROM public.stock_balance sb
   CROSS JOIN input
    JOIN public.branch b ON b.id = sb.branch_id
    JOIN public.product p ON p.id = sb.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.product_batch pb ON pb.id = sb.batch_id
   WHERE sb.deleted_at IS NULL
     AND (COALESCE(p_include_zero, false) OR sb.quantity <> 0)
     AND (p_branch_id IS NULL OR sb.branch_id = p_branch_id)
     AND (p_product_id IS NULL OR sb.product_id = p_product_id)
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR pg_catalog.upper(COALESCE(pb.batch_number, '')) = pg_catalog.upper(input.raw)
       OR pb.barcode = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = app.normalize_barcode(input.raw) AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, b.name, pb.expires_on NULLS FIRST, sb.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500)
$function$;

CREATE OR REPLACE FUNCTION app.import_find_product(p_group_id uuid, p_item jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_legacy text := app.import_text(p_item ->> 'code', 60);
  v_candidate text;
  v_found uuid;
BEGIN
  IF v_legacy IS NOT NULL THEN
    SELECT p.id INTO v_found FROM public.product p
     WHERE p.economic_group_id = p_group_id AND p.legacy_code = v_legacy AND p.deleted_at IS NULL;
    IF v_found IS NOT NULL THEN
      RETURN v_found;
    END IF;
  END IF;
  FOREACH v_candidate IN ARRAY ARRAY[NULLIF(p_item ->> 'gtin', ''), NULLIF(p_item ->> 'tax_gtin', '')] LOOP
    CONTINUE WHEN v_candidate IS NULL OR NOT app.is_valid_gtin(v_candidate);
    SELECT pb.product_id INTO v_found FROM public.product_barcode pb
      JOIN public.product p ON p.id = pb.product_id AND p.deleted_at IS NULL
     WHERE pb.economic_group_id = p_group_id AND pb.code = app.normalize_barcode(v_candidate) AND pb.deleted_at IS NULL
     LIMIT 1;
    IF v_found IS NOT NULL THEN
      RETURN v_found;
    END IF;
  END LOOP;
  RETURN NULL;
END;
$function$;

CREATE OR REPLACE FUNCTION app.link_purchase_item(p_item_id uuid, p_product_id uuid, p_source text DEFAULT 'manual'::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  item public.purchase_invoice_item;
  invoice public.purchase_invoice;
  relation_id uuid;
  found_barcode_id uuid;
  barcode_owner uuid;
  barcode_added boolean := false;
BEGIN
  SELECT * INTO item FROM public.purchase_invoice_item it
   WHERE it.id = p_item_id AND it.economic_group_id = app.current_user_group() AND it.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice_item %s.', p_item_id);
  END IF;
  invoice := app.invoice_for_review(item.invoice_id);
  IF NOT EXISTS (
    SELECT 1 FROM public.product p
     WHERE p.id = p_product_id AND p.economic_group_id = item.economic_group_id AND p.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;

  SELECT ps.id INTO relation_id FROM public.product_supplier ps
   WHERE ps.supplier_id = invoice.supplier_id AND ps.supplier_code = item.supplier_code AND ps.deleted_at IS NULL
     AND ps.product_id = p_product_id;
  IF NOT FOUND THEN
    UPDATE public.product_supplier ps SET deleted_at = pg_catalog.clock_timestamp()
     WHERE ps.supplier_id = invoice.supplier_id AND ps.supplier_code = item.supplier_code AND ps.deleted_at IS NULL;
    INSERT INTO public.product_supplier (economic_group_id, product_id, supplier_id, supplier_code)
    VALUES (item.economic_group_id, p_product_id, invoice.supplier_id, item.supplier_code)
    RETURNING id INTO relation_id;
  END IF;

  IF item.barcode IS NOT NULL AND app.is_valid_gtin(item.barcode) THEN
    SELECT b.id, b.product_id INTO found_barcode_id, barcode_owner FROM public.product_barcode b
     WHERE b.economic_group_id = item.economic_group_id AND b.code = app.normalize_barcode(item.barcode) AND b.deleted_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.product_barcode (economic_group_id, product_id, code)
      VALUES (item.economic_group_id, p_product_id, item.barcode)
      RETURNING id INTO found_barcode_id;
      barcode_owner := p_product_id;
      barcode_added := true;
    END IF;
    IF barcode_owner <> p_product_id THEN
      found_barcode_id := NULL;
    END IF;
  END IF;

  UPDATE public.purchase_invoice_item
     SET product_id = p_product_id, product_supplier_id = relation_id, barcode_id = found_barcode_id, match_source = p_source
   WHERE id = item.id;
  -- Iguais já ligados por este código seguem o produto novo; os que esperavam passam a ter ligação.
  UPDATE public.purchase_invoice_item it
     SET product_id = p_product_id, product_supplier_id = relation_id, barcode_id = NULL, match_source = 'supplier_code'
    FROM public.purchase_invoice i
   WHERE i.id = it.invoice_id AND i.status = 'review' AND i.deleted_at IS NULL AND i.supplier_id = invoice.supplier_id
     AND it.supplier_code = item.supplier_code AND it.id <> item.id AND it.deleted_at IS NULL
     AND it.product_id IS DISTINCT FROM p_product_id;
  RETURN pg_catalog.jsonb_build_object(
    'barcodeAdded', barcode_added,
    'barcodeConflict', item.barcode IS NOT NULL AND app.is_valid_gtin(item.barcode) AND barcode_owner <> p_product_id
  );
END;
$function$;

CREATE OR REPLACE FUNCTION app.product_abc_products(p_branch_id uuid, p_curve text, p_search text DEFAULT NULL::text)
 RETURNS TABLE(product_id uuid, code bigint, name text, category text, curve text, quantity numeric, working_days numeric, monthly_average numeric, calculated_at timestamp with time zone, minimum integer, maximum integer, locked boolean, stock numeric)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT p.id, p.code, p.display_name, c.name, a.curve, a.quantity, a.working_days, a.monthly_average, a.calculated_at,
         l.minimum, l.maximum, COALESCE(l.locked, false),
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = p_branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL)
    FROM public.product_abc a
    JOIN public.product p ON p.id = a.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.product_category c ON c.id = p.category_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = a.branch_id AND l.product_id = a.product_id AND l.deleted_at IS NULL
   WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL AND a.curve IS NOT NULL AND (p_curve IS NULL OR a.curve = p_curve)
     AND a.economic_group_id = app.current_user_group() AND app.has_permission('products.view', p_branch_id)
     AND (NULLIF(pg_catalog.btrim(p_search), '') IS NULL
          OR p.search_text LIKE '%' || app.normalize_search(p_search) || '%'
          OR p.code::text = pg_catalog.btrim(p_search)
          OR EXISTS (SELECT 1 FROM public.product_barcode pb
                      WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(pg_catalog.btrim(p_search))))
   ORDER BY a.monthly_average DESC, p.display_name, p.id
   LIMIT 500
$function$;

CREATE OR REPLACE FUNCTION app.stock_minmax_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL::text, p_status text DEFAULT NULL::text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  win record;
  cut record;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF p_status IS NOT NULL AND p_status NOT IN ('no_curve', 'no_days', 'below', 'within', 'above') THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = 'Filtro de situação.';
  END IF;
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  SELECT * INTO days FROM app.working_days_detail(p_branch_id, win.first_day, win.last_day, win.calendar);

  WITH judged AS (
    SELECT r.*, l.minimum AS saved_minimum, l.maximum AS saved_maximum, COALESCE(l.locked, false) AS locked
      FROM app.stock_minmax_rows(p_branch_id, win.first_day, win.last_day, win.calendar,
                                 cut.sensitivity, cut.floor_quantity, cut.min_sales) r
      LEFT JOIN public.product_stock_level l ON l.branch_id = p_branch_id AND l.product_id = r.product_id AND l.deleted_at IS NULL
  ), listed AS (
    SELECT j.* FROM judged j
     WHERE (p_status IS NULL OR j.status = p_status)
       AND (search IS NULL
            OR j.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR j.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = j.product_id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(search)))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', win.period_days, 'periodFrom', win.first_day, 'periodTo', win.last_day, 'workingDays', days.total,
    'total', (SELECT pg_catalog.count(*) FROM judged),
    'below', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'below'),
    'within', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'within'),
    'above', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'above'),
    'noCurve', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'no_curve'),
    'noDays', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'no_days'),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'path', t.path, 'curve', t.curve,
               'average', t.average, 'daysSource', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.days_source END,
               'minDays', t.min_days, 'maxDays', t.max_days,
               'minimum', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.minimum END,
               'maximum', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.maximum END,
               'stock', t.stock, 'status', t.status,
               'savedMinimum', t.saved_minimum, 'savedMaximum', t.saved_maximum, 'locked', t.locked)
             ORDER BY t.average DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$function$;

CREATE OR REPLACE FUNCTION app.label_products(p_branch_id uuid, p_filter jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_source text := f ->> 'source';
  v_now timestamptz := pg_catalog.now();
  v_since timestamptz;
  v_from timestamptz;
  v_to timestamptz;
  v_query text;
  v_digits text;
  v_picked jsonb;
  v_items jsonb;
BEGIN
  IF p_branch_id IS NULL OR v_group IS NULL OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Etiquetas sem products.view na filial.';
  END IF;
  IF pg_catalog.jsonb_typeof(f) <> 'object' OR v_source IS NULL
     OR v_source NOT IN ('price_changed', 'discount', 'scheduled', 'invoice', 'search', 'ids') THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Origem dos produtos.';
  END IF;
  BEGIN
    v_since := COALESCE((f ->> 'since')::timestamptz, v_now - interval '7 days');
    v_from := (f ->> 'from')::timestamptz;
    v_to := (f ->> 'to')::timestamptz;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Data do filtro.';
  END;

  -- v_picked: [{id, at, price, note}] — o produto, o momento em que os valores valem, o preço que
  -- substitui o vigente (só no agendado) e uma observação para a tela.
  IF v_source = 'price_changed' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'changed_at', x.changed_at) ORDER BY x.changed_at DESC)
      INTO v_picked
      FROM (SELECT pp.product_id, pg_catalog.max(pp.created_at) AS changed_at
              FROM public.product_price pp
             WHERE pp.economic_group_id = v_group AND pp.deleted_at IS NULL AND pp.created_at >= v_since
               AND (pp.branch_id IS NULL OR pp.branch_id = p_branch_id)
             GROUP BY pp.product_id
             ORDER BY 2 DESC
             LIMIT 1001) x;
  ELSIF v_source = 'discount' THEN
    IF COALESCE(f ->> 'mode', 'current') NOT IN ('current', 'starting')
       OR (f ->> 'mode' = 'starting' AND (v_from IS NULL OR v_to IS NULL OR v_to < v_from)) THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Período dos descontos.';
    END IF;
    -- O desconto pode estar no produto ou num conjunto (família de preço, fabricante, categoria, grupos).
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'at', x.at) ORDER BY x.at DESC, x.product_id)
      INTO v_picked
      FROM (SELECT p.id AS product_id, GREATEST(pg_catalog.min(r.valid_from), v_now) AS at
              FROM public.discount_rule r
              JOIN public.product p ON p.economic_group_id = r.economic_group_id AND p.deleted_at IS NULL
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
              LEFT JOIN public.product_category sub ON sub.id = p.category_id
              LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
              LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
             WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL
               AND r.kind IN ('product', 'promotion', 'buy_x_pay_y', 'quantity')
               AND (r.branch_id IS NULL OR r.branch_id = p_branch_id)
               AND CASE r.level
                     WHEN 'product' THEN r.product_id = p.id
                     WHEN 'price_family' THEN r.product_group_id = p.price_family_id
                     WHEN 'pricing_group' THEN r.product_group_id = p.pricing_group_id
                     WHEN 'commission_group' THEN r.product_group_id = p.commission_group_id
                     WHEN 'manufacturer' THEN r.manufacturer_id = cp.manufacturer_id
                     WHEN 'subcategory' THEN r.category_id = sub.id
                     WHEN 'category' THEN r.category_id = cat.id
                     WHEN 'department' THEN r.category_id = dep.id
                     ELSE false
                   END
               AND CASE WHEN f ->> 'mode' = 'starting' THEN r.valid_from >= v_from AND r.valid_from <= v_to
                        ELSE r.valid_from <= v_now AND (r.valid_to IS NULL OR r.valid_to > v_now) END
             GROUP BY p.id
             ORDER BY 2 DESC, 1
             LIMIT 1001) x;
  ELSIF v_source = 'scheduled' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'price', x.price, 'scheduled_for', x.scheduled_for)
                                ORDER BY x.scheduled_for, x.product_id)
      INTO v_picked
      FROM (SELECT DISTINCT ON (d.product_id) d.product_id, d.price, d.scheduled_for
              FROM public.purchase_price_decision d
             WHERE d.economic_group_id = v_group AND d.branch_id = p_branch_id AND d.deleted_at IS NULL
               AND d.status = 'scheduled' AND d.price IS NOT NULL
             ORDER BY d.product_id, d.scheduled_for, d.created_at DESC
             LIMIT 1001) x;
  ELSIF v_source = 'invoice' THEN
    IF COALESCE(f ->> 'invoiceId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Nota de entrada.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'quantity', x.quantity) ORDER BY x.item_number)
      INTO v_picked
      FROM (SELECT it.product_id, pg_catalog.min(it.item_number) AS item_number,
                   pg_catalog.sum(it.quantity * COALESCE(it.posted_fraction, 1)) AS quantity
              FROM public.purchase_invoice_item it
              JOIN public.purchase_invoice i ON i.id = it.invoice_id AND i.deleted_at IS NULL AND i.status = 'posted'
             WHERE it.invoice_id = (f ->> 'invoiceId')::uuid AND i.branch_id = p_branch_id AND it.deleted_at IS NULL
               AND it.product_id IS NOT NULL
             GROUP BY it.product_id
             LIMIT 1001) x;
  ELSIF v_source = 'search' THEN
    v_query := app.normalize_search(pg_catalog.left(COALESCE(f ->> 'query', ''), 100));
    v_digits := pg_catalog.regexp_replace(COALESCE(f ->> 'query', ''), '\D', '', 'g');
    IF pg_catalog.length(COALESCE(v_query, '')) < 2 AND v_digits = '' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Busca curta demais.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id) ORDER BY x.display_name, x.id)
      INTO v_picked
      FROM (SELECT p.id, p.display_name
              FROM public.product p
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
             WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL
               AND ((pg_catalog.length(v_query) >= 2 AND (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE '%' || pg_catalog.replace(pg_catalog.replace(v_query, '%', ''), '_', '') || '%')
                    OR (v_digits <> '' AND pg_catalog.length(v_digits) <= 15 AND p.code = v_digits::bigint)
                    OR (pg_catalog.length(v_digits) >= 8 AND EXISTS (
                          SELECT 1 FROM public.product_barcode e
                           WHERE e.product_id = p.id AND e.deleted_at IS NULL AND e.code = app.normalize_barcode(v_digits))))
             ORDER BY p.display_name, p.id
             LIMIT 1001) x;
  ELSE
    IF pg_catalog.jsonb_typeof(f -> 'ids') IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(f -> 'ids') > 1000
       OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(f -> 'ids') e
                   WHERE pg_catalog.jsonb_typeof(e) <> 'string'
                      OR (e #>> '{}') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Lista de produtos.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', e #>> '{}')) INTO v_picked
      FROM pg_catalog.jsonb_array_elements(f -> 'ids') e;
  END IF;
  v_picked := COALESCE(v_picked, '[]'::jsonb);

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', y.id, 'code', y.code, 'name', y.display_name, 'barcode', y.barcode,
           'changed_at', y.changed_at, 'scheduled_for', y.scheduled_for, 'invoice_quantity', y.invoice_quantity,
           'current_price', y.current_price, 'discount_name', y.discount ->> 'name',
           'data', pg_catalog.jsonb_build_object(
             'product.name', y.display_name, 'product.code', y.code::text, 'product.barcode', y.barcode,
             'product.manufacturer', y.manufacturer, 'product.group', y.grouping, 'product.ncm', y.ncm, 'product.unit', y.unit,
             'product.price', y.price, 'discount.price', (y.discount ->> 'price')::numeric,
             'discount.percent', (y.discount ->> 'percent')::numeric, 'discount.min_quantity', (y.discount ->> 'min_quantity')::integer,
             'discount.valid_until', y.discount ->> 'valid_until')) ORDER BY y.position), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT x.*, app.label_discount(x.id, p_branch_id, x.price, x.at) AS discount
        FROM (
          SELECT p.id, p.code, p.display_name, p.unit, bc.code AS barcode, k.position,
                 COALESCE(m.name, p.own_manufacturer) AS manufacturer, COALESCE(cp.ncm, p.own_ncm) AS ncm,
                 COALESCE(tree.subcategory, tree.category, tree.department) AS grouping,
                 app.effective_price(p.id, p_branch_id) AS current_price,
                 COALESCE((k.item ->> 'price')::numeric, app.effective_price(p.id, p_branch_id)) AS price,
                 COALESCE((k.item ->> 'at')::timestamptz, v_now) AS at,
                 (k.item ->> 'changed_at')::timestamptz AS changed_at, (k.item ->> 'scheduled_for')::date AS scheduled_for,
                 (k.item ->> 'quantity')::numeric AS invoice_quantity
            FROM pg_catalog.jsonb_array_elements(v_picked) WITH ORDINALITY AS k(item, position)
            JOIN public.product p ON p.id = (k.item ->> 'id')::uuid AND p.economic_group_id = v_group AND p.deleted_at IS NULL
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
            LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
            LEFT JOIN LATERAL (
              SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
                     CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
                     CASE c.level WHEN 3 THEN c.name END AS subcategory
                FROM public.product_category c
                LEFT JOIN public.product_category up ON up.id = c.parent_id
                LEFT JOIN public.product_category top ON top.id = up.parent_id
               WHERE c.id = p.category_id
            ) AS tree ON true
           WHERE k.position <= 1000
        ) x
    ) y;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'truncated', pg_catalog.jsonb_array_length(v_picked) > 1000);
END;
$function$;



-- Maiúsculas -------------------------------------------------------------------------------------

/*
 * Grava em maiúscula as colunas informadas no gatilho. Na alteração, só mexe na coluna que mudou:
 * registro antigo (ainda em minúscula) não é reescrito por tabela (nem esbarra em coluna imutável).
 */
CREATE FUNCTION app.uppercase_text() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  new_row jsonb := pg_catalog.to_jsonb(NEW);
  old_row jsonb;
  changes jsonb := '{}'::jsonb;
  col text;
  val text;
BEGIN
  IF TG_OP = 'UPDATE' THEN
    old_row := pg_catalog.to_jsonb(OLD);
  END IF;
  FOR i IN 0 .. TG_NARGS - 1 LOOP
    col := TG_ARGV[i];
    val := new_row ->> col;
    CONTINUE WHEN val IS NULL OR val = pg_catalog.upper(val);
    CONTINUE WHEN TG_OP = 'UPDATE' AND val IS NOT DISTINCT FROM (old_row ->> col);
    changes := changes || pg_catalog.jsonb_build_object(col, pg_catalog.upper(val));
  END LOOP;
  IF changes <> '{}'::jsonb THEN
    NEW := pg_catalog.jsonb_populate_record(NEW, changes);
  END IF;
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION app.uppercase_text() FROM PUBLIC;

-- Produto sem código de barras na planilha: código interno pelo código do produto.
CREATE OR REPLACE FUNCTION app.create_product(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  group_id uuid := app.require_products_manage();
  catalog_id uuid := (p_data ->> 'catalogProductId')::uuid;
  primary_code text := pg_catalog.btrim(p_data ->> 'barcode');
  lookup jsonb := p_data -> 'catalogLookup';
  new_id uuid;
BEGIN
  PERFORM pg_catalog.set_config('app.catalog_source', COALESCE(p_data ->> 'catalogSource', ''), true);
  PERFORM pg_catalog.set_config('app.catalog_lookup',
    CASE WHEN pg_catalog.jsonb_typeof(lookup) = 'object'
              AND NULLIF(pg_catalog.btrim(lookup ->> 'query'), '') IS NOT NULL
              AND pg_catalog.jsonb_typeof(lookup -> 'resultCount') = 'number'
         THEN lookup::text ELSE '' END, true);
  INSERT INTO public.product (
    economic_group_id, catalog_product_id, display_name, own_manufacturer, category_id,
    commission_group_id, pricing_group_id, price_family_id, uses_pmc, online_sale_blocked,
    fraction_quantity, unit, kind
  ) VALUES (
    group_id, catalog_id, pg_catalog.btrim(p_data ->> 'displayName'),
    CASE WHEN catalog_id IS NULL THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') END,
    (p_data ->> 'categoryId')::uuid, (p_data ->> 'commissionGroupId')::uuid,
    (p_data ->> 'pricingGroupId')::uuid, (p_data ->> 'priceFamilyId')::uuid,
    COALESCE((p_data ->> 'usesPmc')::boolean, false),
    COALESCE((p_data ->> 'onlineSaleBlocked')::boolean, false),
    COALESCE((p_data ->> 'fractionQuantity')::numeric, 1),
    app.product_unit_from(p_data, NULL),
    COALESCE(NULLIF(p_data ->> 'kind', ''), 'resale')
  ) RETURNING id INTO new_id;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
  PERFORM pg_catalog.set_config('app.catalog_lookup', '', true);

  -- Sem código de barras e com barcodeFromCode (importação de planilha): código interno montado com
  -- o código do produto novo, com um sufixo se já existir.
  IF NULLIF(primary_code, '') IS NULL AND COALESCE((p_data ->> 'barcodeFromCode')::boolean, false) THEN
    SELECT p.code::text INTO primary_code FROM public.product p WHERE p.id = new_id;
    FOR suffix IN 1 .. 99 LOOP
      EXIT WHEN NOT EXISTS (
        SELECT 1 FROM public.product_barcode pb
         WHERE pb.economic_group_id = group_id AND pb.code = app.normalize_barcode(primary_code) AND pb.deleted_at IS NULL);
      SELECT p.code::text || pg_catalog.lpad(suffix::text, 2, '0') INTO primary_code FROM public.product p WHERE p.id = new_id;
    END LOOP;
    p_data := p_data || pg_catalog.jsonb_build_object('barcodeIsInternal', true);
  END IF;
  IF NULLIF(primary_code, '') IS NULL THEN
    RAISE EXCEPTION 'O produto precisa ter um código de barras principal.'
      USING ERRCODE = 'FA603', DETAIL = 'create_product sem código.';
  END IF;

  PERFORM app.insert_product_barcode(
    group_id, new_id, primary_code, (p_data ->> 'barcodeIsInternal')::boolean, true,
    true, true, NULL, NULL
  );

  IF catalog_id IS NOT NULL THEN
    INSERT INTO public.product_barcode (economic_group_id, product_id, code)
    SELECT group_id, new_id, cb.code
      FROM public.catalog_product_barcode cb
     WHERE cb.catalog_product_id = catalog_id AND cb.deleted_at IS NULL
    ON CONFLICT (economic_group_id, code) WHERE deleted_at IS NULL DO NOTHING;
  END IF;
  RETURN new_id;
END;
$function$;

-- Buscas por nome que comparavam com a grafia digitada.
CREATE OR REPLACE FUNCTION app.upsert_catalog_product(p_item jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  manufacturer_name text := NULLIF(pg_catalog.btrim(p_item ->> 'manufacturer'), '');
  manufacturer uuid;
  codes text[] := ARRAY(
    SELECT DISTINCT pg_catalog.btrim(value)
      FROM pg_catalog.jsonb_array_elements_text(COALESCE(p_item -> 'barcodes', '[]')) AS value
  );
  item_id uuid;
  pmc_item jsonb;
  pmc_state text;
  pmc_region_value text;
  pmc_value numeric;
BEGIN
  IF manufacturer_name IS NOT NULL THEN
    SELECT m.id INTO manufacturer FROM public.catalog_manufacturer m
     WHERE m.name = pg_catalog.upper(manufacturer_name) AND m.deleted_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.catalog_manufacturer (name) VALUES (manufacturer_name)
      RETURNING id INTO manufacturer;
    END IF;
  END IF;

  INSERT INTO public.catalog_product (
    source_key, name, active_ingredient, manufacturer_id, ms_registration, controlled_class, ncm, cest
  ) VALUES (
    p_item ->> 'sourceKey', pg_catalog.btrim(p_item ->> 'name'),
    NULLIF(pg_catalog.btrim(p_item ->> 'activeIngredient'), ''), manufacturer,
    NULLIF(p_item ->> 'msRegistration', ''), NULLIF(p_item ->> 'controlledClass', ''),
    NULLIF(p_item ->> 'ncm', ''), NULLIF(p_item ->> 'cest', '')
  )
  ON CONFLICT (source_key) WHERE deleted_at IS NULL DO UPDATE
    SET name = EXCLUDED.name,
        active_ingredient = EXCLUDED.active_ingredient,
        manufacturer_id = EXCLUDED.manufacturer_id,
        ms_registration = EXCLUDED.ms_registration,
        controlled_class = EXCLUDED.controlled_class,
        ncm = EXCLUDED.ncm,
        cest = EXCLUDED.cest
    -- Item igual não muda de versão, para não descer de novo aos terminais na Etapa 3.
    WHERE (public.catalog_product.name, public.catalog_product.active_ingredient,
           public.catalog_product.manufacturer_id, public.catalog_product.ms_registration,
           public.catalog_product.controlled_class, public.catalog_product.ncm, public.catalog_product.cest)
          IS DISTINCT FROM
          (EXCLUDED.name, EXCLUDED.active_ingredient, EXCLUDED.manufacturer_id, EXCLUDED.ms_registration,
           EXCLUDED.controlled_class, EXCLUDED.ncm, EXCLUDED.cest)
  RETURNING id INTO item_id;

  IF item_id IS NULL THEN
    SELECT cp.id INTO item_id FROM public.catalog_product cp
     WHERE cp.source_key = p_item ->> 'sourceKey' AND cp.deleted_at IS NULL;
  END IF;

  UPDATE public.catalog_product_barcode cb
     SET deleted_at = pg_catalog.clock_timestamp()
   WHERE cb.catalog_product_id = item_id AND cb.deleted_at IS NULL AND cb.code <> ALL (codes);

  INSERT INTO public.catalog_product_barcode (catalog_product_id, code)
  SELECT item_id, requested.code
    FROM pg_catalog.unnest(codes) AS requested(code)
   WHERE NOT EXISTS (
     SELECT 1 FROM public.catalog_product_barcode cb
      WHERE cb.catalog_product_id = item_id AND cb.code = requested.code AND cb.deleted_at IS NULL
   );

  FOR pmc_item IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_item -> 'pmc', '[]')) AS value LOOP
    pmc_state := pmc_item ->> 'state';
    pmc_region_value := NULLIF(pmc_item ->> 'region', '');
    pmc_value := (pmc_item ->> 'value')::numeric;
    IF pmc_value IS DISTINCT FROM (
      SELECT cm.value FROM public.catalog_product_pmc cm
       WHERE cm.catalog_product_id = item_id AND cm.state = pmc_state
         AND cm.pmc_region IS NOT DISTINCT FROM pmc_region_value AND cm.deleted_at IS NULL
       ORDER BY cm.created_at DESC, cm.id DESC LIMIT 1
    ) THEN
      INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value)
      VALUES (item_id, pmc_state, pmc_region_value, pmc_value);
    END IF;
  END LOOP;

  PERFORM app.upsert_catalog_product_taxes(item_id, p_item -> 'taxes');
  RETURN item_id;
END;
$function$;

CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  manager_id uuid;
BEGIN
  INSERT INTO public.role (economic_group_id, name, description, system_key)
  VALUES (p_group_id, 'Administrador', 'Acesso total. Não pode ser alterado.', 'administrator');

  INSERT INTO public.role (economic_group_id, name, description)
  VALUES (p_group_id, 'Gerente', 'Urgências da loja: terminais e senhas temporárias.')
  RETURNING id INTO manager_id;

  INSERT INTO public.role (economic_group_id, name, description) VALUES
    (p_group_id, 'Farmacêutico', 'Libera a venda de controlados no PDV e confere o SNGPC.'),
    (p_group_id, 'Operador de caixa', 'Abre o caixa, vende e orça no PDV.'),
    (p_group_id, 'Balconista', 'Monta orçamentos no PDV para o caixa fechar a venda.');

  -- A liberação do custo e o desconto acima do produto ficam só com o Administrador.
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT manager_id, p.id
    FROM public.permission p
   WHERE p.code IN (
     'users.view', 'users.reset_password', 'terminals.view', 'terminals.request', 'terminals.block',
     'products.view', 'products.abc_manage', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive', 'purchases.checkin_by_invoice',
     'purchases.post', 'purchases.suggest', 'purchases.order', 'purchases.request', 'expenses.view', 'expenses.manage', 'expenses.configure', 'tasks.configure', 'tasks.review', 'schedule.manage', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = pg_catalog.upper('Operador de caixa');
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = pg_catalog.upper('Balconista');
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = pg_catalog.upper('Farmacêutico');
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

-- O motivo gerado pelo sistema também é gravado em maiúscula: o filtro não depende da grafia.
CREATE OR REPLACE FUNCTION app.close_automatic_branch_prices()
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
DECLARE
  v_closed integer;
BEGIN
  CREATE TEMP TABLE automatic_branch_price ON COMMIT DROP AS
  SELECT last.* FROM (
    SELECT DISTINCT ON (pp.product_id, pp.branch_id) pp.*
      FROM public.product_price pp
     WHERE pp.branch_id IS NOT NULL AND pp.deleted_at IS NULL
     ORDER BY pp.product_id, pp.branch_id, pp.created_at DESC, pp.id DESC
  ) last
  WHERE last.price IS NOT NULL AND (last.imported_sale_id IS NOT NULL OR last.reason ILIKE 'Entrada NF-e %');

  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT newest.economic_group_id, newest.product_id, NULL, newest.price, 'Preço da rede: era o preço da filial'
    FROM (
      SELECT DISTINCT ON (a.product_id) a.*
        FROM automatic_branch_price a
       ORDER BY a.product_id, (a.imported_sale_id IS NULL) DESC, a.created_at DESC, a.id DESC
    ) newest
    LEFT JOIN LATERAL (
      SELECT pp.price, pp.created_at FROM public.product_price pp
       WHERE pp.product_id = newest.product_id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
    ) network ON true
   WHERE network.price IS NULL
      OR (newest.imported_sale_id IS NULL AND newest.created_at > network.created_at AND newest.price <> network.price);

  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT a.economic_group_id, a.product_id, a.branch_id, NULL, 'Preço da rede: preço da filial encerrado'
    FROM automatic_branch_price a;
  GET DIAGNOSTICS v_closed = ROW_COUNT;
  DROP TABLE automatic_branch_price;
  RETURN v_closed;
END;
$function$;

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
  RETURN NULL;
END;
$function$;

CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON agreement
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON branch
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'street', 'street_number', 'complement', 'district', 'city');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON branch_group
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON company
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('legal_name', 'trade_name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON customer
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'trade_name', 'street', 'street_number', 'complement', 'district', 'city');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON customer_address
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('street', 'street_number', 'complement', 'district', 'city', 'reference');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON customer_dependent
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON customer_group
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON discount_rule
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON expense_type
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON expense_schedule
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('description');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON fiscal_operation
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON health_professional
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'specialty');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON holiday
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON label_template
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON label_image
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON payment_form
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON payment_form_pix
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('pix_name', 'pix_city');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON pbm_program
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('display_name', 'own_manufacturer', 'unit');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_category
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_group
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_supplier
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('supplier_description');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON region
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON role
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'description');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sales_channel
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sample_count
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sample_count_schedule
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON schedule_shift
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON supplier
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('legal_name', 'trade_name', 'street', 'street_number', 'complement', 'district', 'city');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON task_routine
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('title', 'description');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON terminal
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON user_account
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON catalog_product
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name', 'active_ingredient', 'brand', 'department');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON catalog_manufacturer
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON expense
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('description', 'cancel_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON task
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('title', 'description', 'note', 'cancel_reason', 'rating_comment');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON cash_movement
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON cash_session
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('closing_note');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sale
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('cancel_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sale_return
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sale_delivery_address_change
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('new_address', 'new_reference');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sale_delivery
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('contact_name', 'driver_name', 'reference', 'note', 'address');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON quote
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('contact_name', 'customer_note', 'delivery_address');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON stock_movement
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON stock_count
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('note');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_request
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('note');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_payable_payment
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('note', 'reversal_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON schedule_day
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('note');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON agreement_invoice
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('cancel_reason', 'paid_note');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('cancel_reason', 'discard_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_return
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_price
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_pricing
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON product_rule
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON controlled_dispensing
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('prescriber_name', 'buyer_name', 'patient_name', 'buyer_issuer');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON sngpc_dispensing_complement
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('prescriber_name', 'buyer_name', 'patient_name', 'buyer_issuer');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON credit_operation
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON supervisor_release
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON release_request
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('description', 'answer_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_payable_adjustment
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON quote_item
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('release_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_checkin
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('accept_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON pbm_authorization
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('undo_reason');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON quote_separation_event
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('note');

-- Cadastros que já existem. Se a conversão de uma linha esbarrar em outra regra (nome que ficaria
-- repetido, por exemplo), a linha fica como está e é avisada no log da migration.
CREATE FUNCTION app.tmp_uppercase_existing(p_table text, p_columns text[]) RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  col text;
  row_id uuid;
  skipped integer;
BEGIN
  FOREACH col IN ARRAY p_columns LOOP
    BEGIN
      EXECUTE pg_catalog.format('UPDATE public.%I SET %I = pg_catalog.upper(%I) WHERE %I <> pg_catalog.upper(%I)', p_table, col, col, col, col);
    EXCEPTION WHEN OTHERS THEN
      skipped := 0;
      FOR row_id IN EXECUTE pg_catalog.format('SELECT id FROM public.%I WHERE %I <> pg_catalog.upper(%I)', p_table, col, col) LOOP
        BEGIN
          EXECUTE pg_catalog.format('UPDATE public.%I SET %I = pg_catalog.upper(%I) WHERE id = $1', p_table, col, col) USING row_id;
        EXCEPTION WHEN OTHERS THEN
          skipped := skipped + 1;
        END;
      END LOOP;
      RAISE NOTICE 'Maiúsculas: % linha(s) de %.% ficaram como estavam (%).', skipped, p_table, col, SQLERRM;
    END;
  END LOOP;
END;
$$;
SELECT app.tmp_uppercase_existing('agreement', ARRAY['name']);
SELECT app.tmp_uppercase_existing('branch', ARRAY['name', 'street', 'street_number', 'complement', 'district', 'city']);
SELECT app.tmp_uppercase_existing('branch_group', ARRAY['name']);
SELECT app.tmp_uppercase_existing('company', ARRAY['legal_name', 'trade_name']);
SELECT app.tmp_uppercase_existing('customer', ARRAY['name', 'trade_name', 'street', 'street_number', 'complement', 'district', 'city']);
SELECT app.tmp_uppercase_existing('customer_address', ARRAY['street', 'street_number', 'complement', 'district', 'city', 'reference']);
SELECT app.tmp_uppercase_existing('customer_dependent', ARRAY['name']);
SELECT app.tmp_uppercase_existing('customer_group', ARRAY['name']);
SELECT app.tmp_uppercase_existing('discount_rule', ARRAY['name', 'reason']);
SELECT app.tmp_uppercase_existing('economic_group', ARRAY['name']);
SELECT app.tmp_uppercase_existing('expense_type', ARRAY['name']);
SELECT app.tmp_uppercase_existing('expense_schedule', ARRAY['description']);
SELECT app.tmp_uppercase_existing('fiscal_operation', ARRAY['name']);
SELECT app.tmp_uppercase_existing('health_professional', ARRAY['name', 'specialty']);
SELECT app.tmp_uppercase_existing('holiday', ARRAY['name']);
SELECT app.tmp_uppercase_existing('label_template', ARRAY['name']);
SELECT app.tmp_uppercase_existing('label_image', ARRAY['name']);
SELECT app.tmp_uppercase_existing('payment_form', ARRAY['name']);
SELECT app.tmp_uppercase_existing('payment_form_pix', ARRAY['pix_name', 'pix_city']);
SELECT app.tmp_uppercase_existing('pbm_program', ARRAY['name']);
SELECT app.tmp_uppercase_existing('product', ARRAY['display_name', 'own_manufacturer', 'unit']);
SELECT app.tmp_uppercase_existing('product_category', ARRAY['name']);
SELECT app.tmp_uppercase_existing('product_group', ARRAY['name']);
SELECT app.tmp_uppercase_existing('product_supplier', ARRAY['supplier_description']);
SELECT app.tmp_uppercase_existing('region', ARRAY['name']);
SELECT app.tmp_uppercase_existing('role', ARRAY['name', 'description']);
SELECT app.tmp_uppercase_existing('sales_channel', ARRAY['name']);
SELECT app.tmp_uppercase_existing('sample_count', ARRAY['name']);
SELECT app.tmp_uppercase_existing('sample_count_schedule', ARRAY['name']);
SELECT app.tmp_uppercase_existing('schedule_shift', ARRAY['name']);
SELECT app.tmp_uppercase_existing('supplier', ARRAY['legal_name', 'trade_name', 'street', 'street_number', 'complement', 'district', 'city']);
SELECT app.tmp_uppercase_existing('task_routine', ARRAY['title', 'description']);
SELECT app.tmp_uppercase_existing('terminal', ARRAY['name']);
SELECT app.tmp_uppercase_existing('user_account', ARRAY['name']);
SELECT app.tmp_uppercase_existing('catalog_product', ARRAY['name', 'active_ingredient', 'brand', 'department']);
SELECT app.tmp_uppercase_existing('catalog_manufacturer', ARRAY['name']);
DROP FUNCTION app.tmp_uppercase_existing(text, text[]);
