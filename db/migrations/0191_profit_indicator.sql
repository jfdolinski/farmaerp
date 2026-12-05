-- Up Migration

-- Indicador de lucratividade do item no caixa e no orçamento (nunca no autoatendimento): uma cor por
-- item, pela margem entre o preço à vista (com os descontos automáticos) e o custo médio.
--   Margem = (preço - custo) / preço, a mesma conta da margem mínima.
--   Três percentuais por filial separam as quatro faixas: azul (a partir do primeiro), verde,
--   amarelo e vermelho (de zero até o terceiro). Abaixo de zero é prejuízo: preto.
--   Sem os percentuais, o indicador fica desligado na filial. Item sem custo conhecido não tem cor.
--   A conta é uma função pura (app.profit_band), conferida pelos mesmos casos que o PDV usa
--   (packages/margin-cases/cases.json).

INSERT INTO permission (code, module, name) VALUES
  ('pdv.profit_indicator', 'Vendas', 'Ver a cor da lucratividade do item no caixa e no orçamento');

-- Todos os perfis que já existem passam a ver (o Administrador já pode tudo).
INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.deleted_at IS NULL AND r.system_key IS NULL AND p.code = 'pdv.profit_indicator'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- E os dos grupos novos também (a função é a mesma de antes, com pdv.profit_indicator em todos).
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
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
     'products.view', 'stock.view', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage',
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
$$;

ALTER TABLE branch
  -- Os três vazios: indicador desligado. Preenchidos: azul > verde > amarelo > 0.
  ADD COLUMN profit_blue_percent numeric(5, 2),
  ADD COLUMN profit_green_percent numeric(5, 2),
  ADD COLUMN profit_yellow_percent numeric(5, 2),
  ADD CONSTRAINT branch_profit_bands_check CHECK (
    (profit_blue_percent IS NULL AND profit_green_percent IS NULL AND profit_yellow_percent IS NULL)
    OR (profit_yellow_percent >= 0.01 AND profit_green_percent > profit_yellow_percent
        AND profit_blue_percent > profit_green_percent AND profit_blue_percent <= 99.99)
  );
CREATE OR REPLACE VIEW v_branch WITH (security_invoker = true) AS
  SELECT * FROM branch WHERE deleted_at IS NULL;

-- Liga (com os três percentuais) ou desliga (os três vazios) o indicador na filial.
CREATE FUNCTION app.set_branch_profit_bands(p_branch_id uuid, p_blue numeric, p_green numeric, p_yellow numeric) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  filled integer := pg_catalog.num_nonnulls(p_blue, p_green, p_yellow);
BEGIN
  PERFORM app.require_branch_permission('structure.manage', p_branch_id);
  IF filled NOT IN (0, 3) OR (filled = 3 AND (
       p_yellow < 0.01 OR p_green <= p_yellow OR p_blue <= p_green OR p_blue > 99.99
       OR pg_catalog.round(p_blue, 2) <> p_blue OR pg_catalog.round(p_green, 2) <> p_green OR pg_catalog.round(p_yellow, 2) <> p_yellow)) THEN
    RAISE EXCEPTION 'As faixas de lucratividade são inválidas.'
      USING ERRCODE = 'FA562', DETAIL = pg_catalog.format('azul %s, verde %s, amarelo %s.', p_blue, p_green, p_yellow);
  END IF;
  UPDATE public.branch
     SET profit_blue_percent = p_blue, profit_green_percent = p_green, profit_yellow_percent = p_yellow
   WHERE id = p_branch_id;
END;
$$;

-- A cor do item, pura. p_price: o que o item rende (depois dos descontos); p_cost: o custo dele.
-- Sem custo conhecido (vazio ou zero) ou sem as faixas, não há cor. Margem em % com duas casas
-- (metade para longe do zero).
CREATE FUNCTION app.profit_band(p_price numeric, p_cost numeric, p_blue numeric, p_green numeric, p_yellow numeric) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
           WHEN COALESCE(p_cost, 0) <= 0 OR p_price IS NULL OR p_blue IS NULL OR p_green IS NULL OR p_yellow IS NULL THEN NULL
           -- Prejuízo é vender abaixo do custo, por menos que seja (mesmo que a margem arredonde para zero).
           WHEN p_price < p_cost THEN 'black'
           ELSE (SELECT CASE WHEN m.margin >= p_blue THEN 'blue' WHEN m.margin >= p_green THEN 'green'
                             WHEN m.margin >= p_yellow THEN 'yellow' ELSE 'red' END
                   FROM (SELECT pg_catalog.round((p_price - p_cost) * 100 / p_price, 2) AS margin) m)
         END
$$;

-- As faixas descem para o caixa com os demais parâmetros da filial.
CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime,
             -- Grupo IBS/CBS da reforma tributária na nota (por empresa).
             'ibs_cbs', c.ibs_cbs_enabled
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END,
             -- Responsável técnico da nota (infRespTec); o CSRT desce no envelope do certificado.
             'technical_responsible', app.technical_responsible_public()
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           -- Formas de entrar aceitas neste caixa.
           'auth_methods', (SELECT pg_catalog.to_jsonb(t.auth_methods) FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           -- Margem mínima da venda (vazio: desligada) e se a filial aceita a liberação de quem tem a permissão.
           'min_margin_percent', b.min_margin_percent,
           'min_margin_release', b.min_margin_release,
           -- Faixas da lucratividade do item (vazio: indicador desligado na filial).
           'profit_bands', CASE WHEN b.profit_blue_percent IS NOT NULL THEN pg_catalog.jsonb_build_object(
             'blue', b.profit_blue_percent, 'green', b.profit_green_percent, 'yellow', b.profit_yellow_percent) END,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
           ), '[]'::jsonb),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_branch_profit_bands(uuid, numeric, numeric, numeric), app.profit_band(numeric, numeric, numeric, numeric, numeric) TO farmaerp_app;
