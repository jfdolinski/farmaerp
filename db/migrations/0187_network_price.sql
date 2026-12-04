-- Up Migration

-- Preço de venda é da rede. A grande maioria das redes usa o mesmo preço em todas as lojas: preço
-- específico de filial só existe quando o usuário cadastra na tela do produto.
--   * A importação das NFC-e do sistema anterior grava só o preço da rede (antes gravava também na
--     filial que vendeu).
--   * A atualização de preços da entrada de mercadoria grava o preço da REDE; o custo e a margem
--     continuam na filial da nota. Produto com preço específico em alguma filial aparece com o aviso
--     e o usuário decide, produto a produto, se mantém ou encerra o preço específico.
--   * Os preços de filial criados por importação ou por entrada de nota são encerrados
--     (app.close_automatic_branch_prices); os cadastrados à mão ficam.

-- Preço da rede em vigor (vazio: produto sem preço na rede).
CREATE FUNCTION app.network_price(p_product_id uuid) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pp.price FROM public.product_price pp
   WHERE pp.product_id = p_product_id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
   ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
$$;

-- Filiais com preço específico do produto: [{branch_id, branch_name, price}], por nome.
CREATE FUNCTION app.price_exceptions(p_product_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'branch_id', b.id, 'branch_name', b.name, 'price', last.price) ORDER BY b.name, b.id), '[]'::jsonb)
    FROM public.branch b
    CROSS JOIN LATERAL (
      SELECT pp.price FROM public.product_price pp
       WHERE pp.product_id = p_product_id AND pp.branch_id = b.id AND pp.deleted_at IS NULL
       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
    ) last
   WHERE b.deleted_at IS NULL AND last.price IS NOT NULL
$$;

-- Importação das vendas do sistema anterior: o preço da REDE acompanha a NFC-e mais recente (de
-- qualquer filial). Nota de data igual ou anterior à última usada não muda; preço igual não grava;
-- preço da rede mudado à mão depois da nota fica. Não grava mais preço de filial.
CREATE OR REPLACE FUNCTION app.import_price_from_sale_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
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
       AND pp.reason IS DISTINCT FROM 'Importado da nota'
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
$$;

-- Tela da atualização de preços da nota (a mesma de antes, com o preço da rede e as filiais com
-- preço específico de cada produto; aplicar exige a permissão de preço na rede).
CREATE OR REPLACE FUNCTION app.purchase_price_update(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_branch public.branch;
  v_done public.purchase_price_update;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_branch FROM public.branch b WHERE b.id = v_invoice.branch_id;
  SELECT * INTO v_done FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'posted', v_invoice.status = 'posted',
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'applied', v_done.applied, 'at', v_done.created_at, 'by', (SELECT u.name FROM public.user_account u WHERE u.id = v_done.user_id)) END,
    -- O preço que a nota atualiza é o da rede: precisa da permissão de preço em todas as filiais.
    'can_apply', v_invoice.status = 'posted' AND v_done.id IS NULL AND app.has_permission('products.price', NULL),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int)
        FROM (
          SELECT pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
                   'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
                   'current_price', cur.price, 'network_price', app.network_price(p.id),
                   'exceptions', app.price_exceptions(p.id), 'margin_percent', m.margin_used, 'margin_source', m.source,
                   'suggested_price', app.price_for_margin(pc.entry_cost, m.margin_used),
                   'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                     'id', g.id, 'name', g.name,
                     'products', COALESCE((
                       SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
                                'current_price', app.effective_price_at(o.id, v_branch.id, pg_catalog.now()),
                                'network_price', app.network_price(o.id), 'exceptions', app.price_exceptions(o.id),
                                'has_pmc', app.effective_pmc(o.id, v_branch.state, v_branch.pmc_region) IS NOT NULL)
                              ORDER BY o.display_name, o.id)
                         FROM public.product o
                        WHERE o.price_family_id = p.price_family_id AND o.id <> p.id AND o.deleted_at IS NULL
                     ), '[]'::jsonb)) END
                 ) AS row_data
            FROM public.purchase_invoice_item it
            JOIN public.product p ON p.id = it.product_id
            JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
                 AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
            LEFT JOIN public.product_group g ON g.id = p.price_family_id
            CROSS JOIN LATERAL (SELECT app.effective_price_at(p.id, v_branch.id, pg_catalog.now()) AS price) cur
            CROSS JOIN LATERAL (
              SELECT COALESCE(ep.margin_percent,
                              CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                                   THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                     CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                          WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
                FROM app.effective_pricing(p.id, v_branch.id) ep
            ) m
           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND p.kind = 'resale'
             -- Só o que mudou de custo; produto com PMC fica de fora.
             AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
             AND app.effective_pmc(p.id, v_branch.state, v_branch.pmc_region) IS NULL
        ) rows
    ), '[]'::jsonb));
END;
$$;

-- Aplica os preços escolhidos ([{product_id, price, family, close_exceptions}]): o preço da REDE com
-- o motivo da nota, a família quando pedido (menos quem tem PMC), e o custo e a margem do cadastro
-- na filial da nota. close_exceptions: encerra os preços específicos de filial do produto (e da
-- família, quando ela entra); sem ele, as filiais com preço específico continuam com o delas.
CREATE OR REPLACE FUNCTION app.apply_purchase_prices(p_invoice_id uuid, p_items jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_branch public.branch;
  v_screen jsonb;
  v_entry jsonb;
  v_row jsonb;
  v_price numeric;
  v_cost numeric;
  v_reason text;
  v_close boolean;
  v_target record;
  v_exception record;
  v_applied integer := 0;
BEGIN
  IF NOT app.has_permission('products.price', NULL) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'apply_purchase_prices sem products.price na rede.';
  END IF;
  IF v_invoice.status <> 'posted' OR EXISTS (
    SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A atualização de preços desta nota não está disponível.' USING ERRCODE = 'FA636', DETAIL = v_invoice.status;
  END IF;
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) > 990 THEN
    RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Lista de preços.';
  END IF;
  SELECT * INTO v_branch FROM public.branch b WHERE b.id = v_invoice.branch_id;
  v_screen := app.purchase_price_update(v_invoice.id) -> 'items';
  v_reason := pg_catalog.format('Entrada NF-e %s série %s', v_invoice.number, v_invoice.series);
  FOR v_entry IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
    -- Só produto que está na tela da nota, com preço positivo de até 2 casas.
    SELECT value INTO v_row FROM pg_catalog.jsonb_array_elements(v_screen) WHERE value ->> 'product_id' = v_entry ->> 'product_id';
    IF v_row IS NULL OR pg_catalog.jsonb_typeof(v_entry -> 'price') <> 'number'
       OR pg_catalog.jsonb_typeof(COALESCE(v_entry -> 'close_exceptions', 'false'::jsonb)) <> 'boolean' THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Produto fora da nota, preço ou escolha.';
    END IF;
    v_price := (v_entry ->> 'price')::numeric;
    IF v_price <= 0 OR v_price <> pg_catalog.round(v_price, 2) OR v_price > 9999999 THEN
      RAISE EXCEPTION 'Os preços informados são inválidos.' USING ERRCODE = 'FA637', DETAIL = 'Preço.';
    END IF;
    v_cost := (v_row ->> 'entry_cost')::numeric;
    v_close := COALESCE((v_entry ->> 'close_exceptions')::boolean, false);
    -- O produto da nota e, quando pedido, os da família de preço (menos os que têm PMC).
    FOR v_target IN
      SELECT (v_row ->> 'product_id')::uuid AS product_id, v_reason AS reason, true AS main
      UNION ALL
      SELECT (f ->> 'product_id')::uuid, v_reason || ' (família de preço)', false
        FROM pg_catalog.jsonb_array_elements(v_row #> '{family,products}') f
       WHERE COALESCE((v_entry ->> 'family')::boolean, false)
         AND v_row -> 'family' IS NOT NULL AND v_row -> 'family' <> 'null'::jsonb
         AND NOT (f ->> 'has_pmc')::boolean
    LOOP
      IF v_target.main OR app.network_price(v_target.product_id) IS DISTINCT FROM v_price THEN
        PERFORM app.set_product_price(v_target.product_id, NULL, v_price, v_target.reason);
        v_applied := v_applied + 1;
      END IF;
      IF v_close THEN
        FOR v_exception IN
          SELECT (e ->> 'branch_id')::uuid AS branch_id FROM pg_catalog.jsonb_array_elements(app.price_exceptions(v_target.product_id)) e
        LOOP
          PERFORM app.set_product_price(v_target.product_id, v_exception.branch_id, NULL, v_target.reason || ': preço específico encerrado');
        END LOOP;
      END IF;
    END LOOP;
    -- Custo e margem do cadastro na filial: o da entrada e a margem que o preço dá sobre ele.
    INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
    VALUES (v_invoice.economic_group_id, (v_row ->> 'product_id')::uuid, v_branch.id,
            CASE WHEN v_price > v_cost THEN pg_catalog.round((v_price - v_cost) * 100 / v_price, 2) ELSE 0 END,
            v_cost, v_reason, app.current_user_id());
  END LOOP;
  INSERT INTO public.purchase_price_update (economic_group_id, branch_id, invoice_id, applied, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_applied, app.current_user_id());
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'prices_updated',
          pg_catalog.jsonb_build_object('applied', v_applied, 'chosen', pg_catalog.jsonb_array_length(p_items)), app.current_user_id());
  RETURN v_applied;
END;
$$;

-- Encerra os preços de filial que não foram cadastrados à mão: os da importação das NFC-e (têm a
-- nota importada) e os das entradas de mercadoria (motivo "Entrada NF-e ..."). O preço da entrada
-- mais nova que o preço da rede vira o preço da rede antes (era o preço que a loja praticava);
-- produto sem preço na rede também fica com o da filial. Devolve quantos preços encerrou.
-- Roda uma vez aqui; não é chamada pela aplicação.
CREATE FUNCTION app.close_automatic_branch_prices() RETURNS integer
LANGUAGE plpgsql
SET search_path = ''
AS $$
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
  WHERE last.price IS NOT NULL AND (last.imported_sale_id IS NOT NULL OR last.reason LIKE 'Entrada NF-e %');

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
$$;

SELECT app.close_automatic_branch_prices();

GRANT EXECUTE ON FUNCTION app.network_price(uuid), app.price_exceptions(uuid) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
REVOKE ALL ON FUNCTION app.close_automatic_branch_prices() FROM farmaerp_app;
