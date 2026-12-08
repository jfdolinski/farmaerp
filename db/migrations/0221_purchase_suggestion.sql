-- Estoque, fase 5: sugestão de compra.
--
-- Entra o produto com mínimo e máximo gravados (fase 4) cujo estoque disponível (estoque de agora +
-- mercadoria a caminho) está no mínimo ou abaixo dele. A quantidade é o que falta para o máximo,
-- arredondada para cima em embalagens fechadas. O fornecedor é o da última compra do produto na
-- filial. Nada é gravado: a retaguarda confere, ajusta e exporta.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.suggest', 'Compras', 'Ver a sugestão de compra pelo estoque mínimo e máximo');

-- Quem já lança notas de compra passa a ver a sugestão.
INSERT INTO role_permission (role_id, permission_id)
SELECT DISTINCT rp.role_id, p.id
  FROM role_permission rp
  JOIN permission posted ON posted.id = rp.permission_id AND posted.code = 'purchases.post'
  JOIN role r ON r.id = rp.role_id AND r.deleted_at IS NULL AND r.system_key IS NULL
 CROSS JOIN permission p
 WHERE rp.deleted_at IS NULL AND p.code = 'purchases.suggest'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = rp.role_id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também vê a sugestão de compra.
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
     'purchases.post', 'purchases.suggest', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$

;

-- Sugestão de compra da filial. p_supplier_id filtra por fornecedor; p_without_supplier, pelos
-- produtos que nunca foram comprados. Devolve os totais, os fornecedores da sugestão toda (para o
-- filtro) e até 1000 produtos, por fornecedor e nome.
--   Mercadoria a caminho: itens de notas de compra da filial em conferência, emitidas nos últimos 30
--   dias, já em unidades de estoque.
--   Fica fora o produto inativo, bloqueado ou sob encomenda na filial.
--   Sobra: filiais que a pessoa vê com o mesmo produto acima do máximo gravado.
CREATE FUNCTION app.purchase_suggestion(p_branch_id uuid, p_supplier_id uuid DEFAULT NULL, p_without_supplier boolean DEFAULT false,
                                        p_search text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.suggest', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest.';
  END IF;

  WITH level AS (
    SELECT l.product_id, l.minimum, l.maximum, l.locked, p.code, p.display_name AS name, p.search_text, p.fraction_quantity,
           (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
             WHERE sb.branch_id = p_branch_id AND sb.product_id = l.product_id AND sb.deleted_at IS NULL) AS stock,
           (SELECT COALESCE(pg_catalog.sum(pg_catalog.round(
                     it.quantity * app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id), 3)), 0)
              FROM public.purchase_invoice_item it
              JOIN public.purchase_invoice i ON i.id = it.invoice_id AND i.deleted_at IS NULL AND i.status = 'review'
             WHERE it.product_id = l.product_id AND it.branch_id = p_branch_id AND it.deleted_at IS NULL
               AND i.issued_at >= pg_catalog.now() - INTERVAL '30 days') AS incoming
      FROM public.product_stock_level l
      JOIN public.product p ON p.id = l.product_id AND p.deleted_at IS NULL
     WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_branch_status s
                        WHERE s.product_id = l.product_id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
                          AND s.status <> 'active')
  ), due AS (
    SELECT l.*, l.stock + l.incoming AS available, l.maximum - (l.stock + l.incoming) AS needed
      FROM level l
     WHERE l.stock + l.incoming <= l.minimum AND l.maximum - (l.stock + l.incoming) > 0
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
  ), listed AS (
    SELECT p.* FROM priced p
     WHERE (p_supplier_id IS NULL OR p.supplier_id = p_supplier_id)
       AND (NOT COALESCE(p_without_supplier, false) OR p.supplier_id IS NULL)
       AND (search IS NULL
            OR p.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR p.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM priced),
    'withoutSupplier', (SELECT pg_catalog.count(*) FROM priced p WHERE p.supplier_id IS NULL),
    'estimatedTotal', (SELECT COALESCE(pg_catalog.sum(p.total), 0) FROM priced p),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.supplier_id, 'name', g.supplier_name, 'products', g.products, 'total', g.total)
                                  ORDER BY g.supplier_name, g.supplier_id)
        FROM (SELECT p.supplier_id, p.supplier_name, pg_catalog.count(*) AS products, COALESCE(pg_catalog.sum(p.total), 0) AS total
                FROM priced p WHERE p.supplier_id IS NOT NULL GROUP BY p.supplier_id, p.supplier_name) g), '[]'::jsonb),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'listedTotal', (SELECT COALESCE(pg_catalog.sum(l.total), 0) FROM listed l),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'barcode', t.barcode, 'curve', t.curve,
               'supplierId', t.supplier_id, 'supplierName', t.supplier_name, 'supplierCode', t.supplier_code,
               'stock', t.stock, 'incoming', t.incoming, 'minimum', t.minimum, 'maximum', t.maximum, 'locked', t.locked,
               'needed', t.needed, 'pack', t.pack, 'packs', t.packs, 'suggested', t.suggested,
               'lastCost', t.last_cost, 'lastPurchaseAt', t.last_purchase_at, 'total', t.total, 'surplus', t.surplus)
             ORDER BY t.supplier_name NULLS LAST, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.supplier_name NULLS LAST, l.name, l.product_id LIMIT 1000) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_suggestion(uuid, uuid, boolean, text) TO farmaerp_app;
