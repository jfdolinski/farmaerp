-- Up Migration

-- Ajuste do estoque pela contagem por amostra com permissão própria.
--   Até aqui, resolver a diferença da contagem ajustando o estoque pedia stock.adjust, que também
--   libera o ajuste manual, o inventário e o estorno de movimentação. Agora existe
--   stock.sample_adjust, que vale só para as diferenças da contagem por amostra.
--   O Gerente fica com a permissão nova e deixa de ter stock.adjust (recebida na 0197): ajusta
--   pela contagem, dentro do limite de valor do perfil, e não faz ajuste manual nem estorno.
--   O Administrador tem todas.

INSERT INTO permission (code, module, name) VALUES
  ('stock.sample_adjust', 'Estoque', 'Ajustar o estoque pelas diferenças da contagem por amostra');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL
   AND p.code = 'stock.sample_adjust'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- Exclusão lógica do stock.adjust que a 0197 deu ao Gerente.
UPDATE role_permission rp
   SET deleted_at = now()
  FROM role r, permission p
 WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   AND r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL
   AND p.code = 'stock.adjust';

-- O Gerente dos grupos novos: a mesma função, com stock.sample_adjust no lugar de stock.adjust.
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
     'products.view', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive',
     'purchases.post', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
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
$function$;

-- A tela mostra o ajuste para quem tem a permissão nova.
-- Uma contagem com os produtos: o motivo de cada um estar na amostra, o saldo do sistema na hora
-- da contagem, o contado, a diferença e o que foi feito com ela.
CREATE OR REPLACE FUNCTION app.sample_count_detail(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  parent public.sample_count;
BEGIN
  SELECT * INTO parent FROM public.sample_count c
   WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', parent.branch_id);
  RETURN pg_catalog.jsonb_build_object(
    'id', parent.id, 'name', parent.name, 'branchId', parent.branch_id,
    'branchName', (SELECT b.name FROM public.branch b WHERE b.id = parent.branch_id),
    'assigneeName', (SELECT u.name FROM public.user_account u WHERE u.id = parent.assignee_id),
    'dueOn', parent.due_on, 'status', parent.status, 'countedAt', parent.counted_at, 'closedAt', parent.closed_at,
    'closedByName', (SELECT u.name FROM public.user_account u WHERE u.id = parent.closed_by),
    'canAdjust', app.has_permission('stock.sample_adjust', parent.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', i.id, 'productId', p.id, 'code', p.code, 'name', p.display_name, 'reasons', i.reasons,
               'systemQuantity', i.system_quantity, 'countedQuantity', i.counted_quantity,
               'difference', i.counted_quantity - i.system_quantity,
               'differenceValue', pg_catalog.round((i.counted_quantity - i.system_quantity) * COALESCE(app.average_cost(p.id, parent.branch_id), 0), 2),
               'countedAt', i.counted_at, 'byBatch', app.batch_required(p.id, parent.branch_id),
               'resolution', i.resolution, 'resolvedAt', i.resolved_at,
               'resolvedByName', (SELECT u.name FROM public.user_account u WHERE u.id = i.resolved_by))
             ORDER BY (i.counted_quantity IS DISTINCT FROM i.system_quantity) DESC, p.display_name, i.id)
        FROM public.sample_count_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.count_id = parent.id AND i.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- O ajuste pede stock.sample_adjust (manter o saldo continua pedindo só stock.sample_schedule).
CREATE OR REPLACE FUNCTION app.resolve_sample_count_items(p_count_id uuid, p_item_ids uuid[], p_action text)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  parent public.sample_count;
  item public.sample_count_item;
  delta numeric;
  movement uuid;
  done integer := 0;
BEGIN
  SELECT * INTO parent FROM public.sample_count c
   WHERE c.id = p_count_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count %s.', p_count_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', parent.branch_id);
  IF p_action IS NULL OR p_action NOT IN ('adjust', 'keep') OR COALESCE(pg_catalog.cardinality(p_item_ids), 0) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Ação ou itens inválidos.';
  END IF;
  IF p_action = 'adjust' THEN
    PERFORM app.require_stock_permission('stock.sample_adjust', parent.branch_id);
  END IF;
  IF parent.status = 'closed' THEN
    RAISE EXCEPTION 'Esta contagem já foi conferida.'
      USING ERRCODE = 'FA576', DETAIL = pg_catalog.format('sample_count %s fechada.', parent.id);
  END IF;
  FOR item IN
    SELECT * FROM public.sample_count_item i
     WHERE i.count_id = parent.id AND i.id = ANY (p_item_ids) AND i.deleted_at IS NULL
     ORDER BY i.id
     FOR UPDATE
  LOOP
    delta := item.counted_quantity - item.system_quantity;
    IF item.counted_quantity IS NULL OR delta = 0 OR item.resolution IS NOT NULL THEN
      RAISE EXCEPTION 'Este item não tem diferença para resolver.'
        USING ERRCODE = 'FA578', DETAIL = pg_catalog.format('sample_count_item %s.', item.id);
    END IF;
    movement := NULL;
    IF p_action = 'adjust' THEN
      IF app.batch_required(item.product_id, parent.branch_id) THEN
        RAISE EXCEPTION 'Este produto é controlado por lote e não pode ser ajustado por aqui.'
          USING ERRCODE = 'FA579', DETAIL = pg_catalog.format('Produto %s.', item.product_id);
      END IF;
      INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason)
      VALUES (parent.economic_group_id, parent.branch_id, item.product_id, 'inventory', delta,
              pg_catalog.format('Contagem por amostra de %s', pg_catalog.to_char(parent.due_on, 'DD/MM/YYYY')))
      RETURNING id INTO movement;
      PERFORM app.require_value_release(
        'stock_loss', 'stock.count', 'stock.sample_adjust', parent.branch_id,
        app.stock_movement_value(item.product_id, parent.branch_id, delta), NULL, movement);
    END IF;
    UPDATE public.sample_count_item
       SET resolution = CASE p_action WHEN 'adjust' THEN 'adjusted' ELSE 'kept' END, movement_id = movement,
           resolved_at = pg_catalog.now(), resolved_by = app.current_user_id()
     WHERE id = item.id;
    done := done + 1;
  END LOOP;
  IF done <> pg_catalog.cardinality(p_item_ids) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Item fora desta contagem.';
  END IF;
  RETURN done;
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
