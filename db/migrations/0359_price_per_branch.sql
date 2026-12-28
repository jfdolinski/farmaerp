-- Up Migration

-- Preço só por filial, com loja referência (pedido de 28/12/2026). Não existe mais "preço da rede":
--   * Cada rede tem uma loja referência (branch.price_reference). Mudar custo, margem ou preço nela
--     muda em todas as filiais, inclusive nas que tinham preço próprio; em outra filial, só nela.
--   * Entrada de nota, manutenção de produtos e importação mudam todas as filiais.
--   * Por dentro, a linha sem filial (branch_id vazio) de product_price e product_pricing é o valor de
--     TODAS as filiais, igual ao da loja referência, que nunca tem linha própria. A filial com valor
--     diferente tem a linha dela; mudar todas encerra essas linhas (linha nova vazia, com o histórico).
--   * Custo de referência vazio é preenchido com o custo da última entrada.

ALTER TABLE branch ADD COLUMN price_reference boolean NOT NULL DEFAULT false;
-- security_invoker precisa ser repetido: CREATE OR REPLACE substitui as opções da view.
CREATE OR REPLACE VIEW v_branch WITH (security_invoker = true) AS
  SELECT * FROM branch WHERE deleted_at IS NULL;

CREATE FUNCTION app.price_reference_branch(p_group_id uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE c.economic_group_id = p_group_id AND b.price_reference AND b.deleted_at IS NULL
   ORDER BY b.created_at, b.id LIMIT 1
$$;

-- Onde a mudança vale: vazio é em todas as filiais (sem filial informada ou a loja referência).
CREATE FUNCTION app.price_scope(p_group_id uuid, p_branch_id uuid) RETURNS uuid
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT NULLIF(p_branch_id, app.price_reference_branch(p_group_id))
$$;

-- A primeira filial da rede é a referência até alguém trocar.
CREATE FUNCTION app.default_price_reference() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  NEW.price_reference := NEW.deleted_at IS NULL AND app.price_reference_branch(
    (SELECT c.economic_group_id FROM public.company c WHERE c.id = NEW.company_id)) IS NULL;
  RETURN NEW;
END;
$$;
CREATE TRIGGER default_price_reference BEFORE INSERT ON branch
  FOR EACH ROW EXECUTE FUNCTION app.default_price_reference();

-- Preço próprio em vigor da filial, por produto.
CREATE FUNCTION app.branch_own_prices(p_branch_id uuid) RETURNS TABLE (economic_group_id uuid, product_id uuid, price numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT last.economic_group_id, last.product_id, last.price
    FROM (SELECT DISTINCT ON (pp.product_id) pp.economic_group_id, pp.product_id, pp.price
            FROM public.product_price pp
           WHERE pp.branch_id = p_branch_id AND pp.deleted_at IS NULL
           ORDER BY pp.product_id, pp.created_at DESC, pp.id DESC) last
   WHERE last.price IS NOT NULL
$$;

-- Margem e custo próprios em vigor da filial, por produto (os dois vazios: linha encerrada).
CREATE FUNCTION app.branch_own_pricing(p_branch_id uuid)
RETURNS TABLE (economic_group_id uuid, product_id uuid, margin_percent numeric, reference_cost numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT last.economic_group_id, last.product_id, last.margin_percent, last.reference_cost
    FROM (SELECT DISTINCT ON (pp.product_id) pp.economic_group_id, pp.product_id, pp.margin_percent, pp.reference_cost
            FROM public.product_pricing pp
           WHERE pp.branch_id = p_branch_id AND pp.deleted_at IS NULL
           ORDER BY pp.product_id, pp.created_at DESC, pp.id DESC) last
   WHERE last.margin_percent IS NOT NULL OR last.reference_cost IS NOT NULL
$$;

-- Margem e custo que valem na filial; sem filial, os de todas (os da loja referência). Cada um dos
-- dois que a filial não tem vem da linha de todas.
CREATE OR REPLACE FUNCTION app.effective_pricing(p_product_id uuid, p_branch_id uuid, OUT margin_percent numeric, OUT reference_cost numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(own.margin_percent, everyone.margin_percent), COALESCE(own.reference_cost, everyone.reference_cost)
    FROM (SELECT 1) one
    LEFT JOIN LATERAL (
      SELECT pp.margin_percent, pp.reference_cost FROM public.product_pricing pp
       WHERE pp.product_id = p_product_id AND pp.branch_id = p_branch_id AND pp.deleted_at IS NULL
       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) own ON true
    LEFT JOIN LATERAL (
      SELECT pp.margin_percent, pp.reference_cost FROM public.product_pricing pp
       WHERE pp.product_id = p_product_id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) everyone ON true
$$;

-- Troca a loja referência sem mudar o que cada filial pratica: quem usava o valor de todas fica com
-- ele na própria linha quando a nova referência tem outro; o dela vira o de todas; e a linha própria
-- dela se encerra. Nessa ordem: o preço de nenhuma filial passa por um valor intermediário.
CREATE FUNCTION app.apply_price_reference(p_group_id uuid, p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_reason CONSTANT text := 'Troca da loja referência';
BEGIN
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT own.economic_group_id, own.product_id, b.id, app.network_price(own.product_id), v_reason
    FROM app.branch_own_prices(p_branch_id) own
    CROSS JOIN public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p_group_id
   WHERE b.deleted_at IS NULL AND b.id <> p_branch_id
     AND app.network_price(own.product_id) <> own.price
     AND NOT EXISTS (
       SELECT 1 FROM (SELECT pp.price FROM public.product_price pp
                       WHERE pp.product_id = own.product_id AND pp.branch_id = b.id AND pp.deleted_at IS NULL
                       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) last
        WHERE last.price IS NOT NULL);
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT own.economic_group_id, own.product_id, NULL, own.price, v_reason
    FROM app.branch_own_prices(p_branch_id) own
   WHERE app.network_price(own.product_id) IS DISTINCT FROM own.price;
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT own.economic_group_id, own.product_id, p_branch_id, NULL, v_reason
    FROM app.branch_own_prices(p_branch_id) own;

  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  SELECT own.economic_group_id, own.product_id, b.id, now_at.margin_percent, now_at.reference_cost, v_reason, app.current_user_id()
    FROM app.branch_own_pricing(p_branch_id) own
    CROSS JOIN LATERAL app.effective_pricing(own.product_id, p_branch_id) next
    CROSS JOIN public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p_group_id
    CROSS JOIN LATERAL app.effective_pricing(own.product_id, b.id) now_at
    LEFT JOIN LATERAL (
      SELECT pp.margin_percent, pp.reference_cost FROM public.product_pricing pp
       WHERE pp.product_id = own.product_id AND pp.branch_id = b.id AND pp.deleted_at IS NULL
       ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) last ON true
   WHERE b.deleted_at IS NULL AND b.id <> p_branch_id
     -- Só quem mudaria: o que a filial herda (a margem, o custo ou os dois) é diferente na nova referência.
     AND ((now_at.margin_percent IS NOT NULL AND now_at.margin_percent IS DISTINCT FROM COALESCE(last.margin_percent, next.margin_percent))
       OR (now_at.reference_cost IS NOT NULL AND now_at.reference_cost IS DISTINCT FROM COALESCE(last.reference_cost, next.reference_cost)));
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  SELECT own.economic_group_id, own.product_id, NULL, COALESCE(own.margin_percent, everyone.margin_percent),
         COALESCE(own.reference_cost, everyone.reference_cost), v_reason, app.current_user_id()
    FROM app.branch_own_pricing(p_branch_id) own
    CROSS JOIN LATERAL app.effective_pricing(own.product_id, NULL) everyone;
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  SELECT own.economic_group_id, own.product_id, p_branch_id, NULL, NULL, v_reason, app.current_user_id()
    FROM app.branch_own_pricing(p_branch_id) own;

  UPDATE public.branch b SET price_reference = (b.id = p_branch_id)
    FROM public.company c
   WHERE c.id = b.company_id AND c.economic_group_id = p_group_id AND b.deleted_at IS NULL
     AND b.price_reference IS DISTINCT FROM (b.id = p_branch_id);
END;
$$;

-- Cadastro das empresas e filiais: escolher a loja referência.
CREATE FUNCTION app.set_price_reference(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.require_structure_manage();
BEGIN
  PERFORM 1 FROM public.economic_group g WHERE g.id = v_group FOR UPDATE;
  IF NOT EXISTS (
    SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = v_group
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF app.price_reference_branch(v_group) IS DISTINCT FROM p_branch_id THEN
    PERFORM app.apply_price_reference(v_group, p_branch_id);
  END IF;
END;
$$;

-- Excluída a loja referência, a filial mais antiga que sobrou assume.
CREATE FUNCTION app.replace_price_reference() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid;
  v_next uuid;
BEGIN
  SELECT c.economic_group_id INTO v_group FROM public.company c WHERE c.id = NEW.company_id;
  SELECT b.id INTO v_next FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE c.economic_group_id = v_group AND b.deleted_at IS NULL
   ORDER BY b.created_at, b.id LIMIT 1;
  IF v_next IS NOT NULL THEN
    PERFORM app.apply_price_reference(v_group, v_next);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER replace_price_reference AFTER UPDATE OF deleted_at ON branch
  FOR EACH ROW WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND OLD.price_reference)
  EXECUTE FUNCTION app.replace_price_reference();

-- Encerra os preços próprios do produto: as filiais passam ao preço de todas.
CREATE FUNCTION app.close_branch_prices(p_product_id uuid, p_reason text) RETURNS void
LANGUAGE sql
SET search_path = ''
AS $$
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT last.economic_group_id, last.product_id, last.branch_id, NULL, NULLIF(pg_catalog.btrim(p_reason), '')
    FROM (SELECT DISTINCT ON (pp.branch_id) pp.* FROM public.product_price pp
           WHERE pp.product_id = p_product_id AND pp.branch_id IS NOT NULL AND pp.deleted_at IS NULL
           ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC) last
   WHERE last.price IS NOT NULL
$$;

-- Grava margem e custo para todas as filiais. Custo novo vale para todas; só a margem mudando, cada
-- filial com custo próprio fica com ele, e a margem dela é a do preço que ela pratica.
CREATE FUNCTION app.write_product_pricing(p_product public.product, p_margin numeric, p_cost numeric, p_reason text, p_close boolean)
RETURNS uuid
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_reason text := NULLIF(pg_catalog.btrim(p_reason), '');
  v_id uuid;
BEGIN
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  VALUES (p_product.economic_group_id, p_product.id, NULL, p_margin, p_cost, v_reason, app.current_user_id())
  RETURNING id INTO v_id;
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  SELECT p_product.economic_group_id, p_product.id, last.branch_id, calc.margin,
         CASE WHEN NOT p_close THEN last.reference_cost END, v_reason, app.current_user_id()
    FROM (SELECT DISTINCT ON (pp.branch_id) pp.* FROM public.product_pricing pp
           WHERE pp.product_id = p_product.id AND pp.branch_id IS NOT NULL AND pp.deleted_at IS NULL
           ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC) last
    CROSS JOIN LATERAL (SELECT app.effective_price(p_product.id, last.branch_id) AS price) cur
    CROSS JOIN LATERAL (
      SELECT CASE WHEN p_close OR last.reference_cost IS NULL THEN NULL
                  WHEN last.reference_cost > 0 AND cur.price > 0
                  THEN LEAST(GREATEST(pg_catalog.round((cur.price - last.reference_cost) / cur.price * 100, 2), 0), 99.99)
                  ELSE p_margin END AS margin
    ) calc
   WHERE (last.margin_percent IS NOT NULL OR last.reference_cost IS NOT NULL)
     AND (p_close OR last.margin_percent IS DISTINCT FROM calc.margin);
  RETURN v_id;
END;
$$;

-- Preço: sem filial ou na loja referência, muda em todas (e precisa da permissão em todas); em outra
-- filial, só nela. Vazio numa filial volta ao preço de todas.
CREATE OR REPLACE FUNCTION app.set_product_price(p_product_id uuid, p_branch_id uuid, p_price numeric, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.lock_product(p_product_id);
  v_branch uuid := app.price_scope(target.economic_group_id, p_branch_id);
  branch_row public.branch;
  new_id uuid;
BEGIN
  IF NOT app.has_permission('products.price', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'set_product_price sem products.price.';
  END IF;

  IF v_branch IS NOT NULL THEN
    SELECT b.* INTO branch_row
      FROM public.branch b
      JOIN public.company c ON c.id = b.company_id
     WHERE b.id = v_branch AND b.deleted_at IS NULL AND c.economic_group_id = target.economic_group_id;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
    END IF;
    -- Sem preço próprio, a filial volta ao de todas, que também precisa caber no PMC dela.
    PERFORM app.assert_price_within_pmc(target, branch_row, COALESCE(p_price, app.network_price(target.id)));
  ELSE
    FOR branch_row IN
      SELECT b.*
        FROM public.branch b
        JOIN public.company c ON c.id = b.company_id
       WHERE c.economic_group_id = target.economic_group_id AND b.deleted_at IS NULL
    LOOP
      PERFORM app.assert_price_within_pmc(target, branch_row, p_price);
    END LOOP;
  END IF;

  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  VALUES (target.economic_group_id, target.id, v_branch, p_price, NULLIF(pg_catalog.btrim(p_reason), ''))
  RETURNING id INTO new_id;
  IF v_branch IS NULL THEN
    PERFORM app.close_branch_prices(target.id, p_reason);
  END IF;
  RETURN new_id;
END;
$$;

CREATE OR REPLACE FUNCTION app.set_product_pricing(p_product_id uuid, p_branch_id uuid, p_margin numeric, p_cost numeric, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product := app.lock_product(p_product_id);
  v_branch uuid := app.price_scope(v_product.economic_group_id, p_branch_id);
  v_current record;
  v_id uuid;
BEGIN
  IF NOT app.has_permission('products.price', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'set_product_pricing sem products.price.';
  END IF;
  IF v_branch IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.id = v_branch AND b.deleted_at IS NULL AND c.economic_group_id = v_product.economic_group_id
  ) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.' USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF p_margin IS NULL AND p_cost IS NULL THEN
    RAISE EXCEPTION 'Informe a margem ou o custo.' USING ERRCODE = 'FA635', DETAIL = 'Margem e custo vazios.';
  END IF;
  IF v_branch IS NULL THEN
    SELECT * INTO v_current FROM app.effective_pricing(v_product.id, NULL);
    RETURN app.write_product_pricing(v_product, p_margin, p_cost, p_reason,
                                     p_cost IS NOT NULL AND p_cost IS DISTINCT FROM v_current.reference_cost);
  END IF;
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  VALUES (v_product.economic_group_id, v_product.id, v_branch, p_margin, p_cost, NULLIF(pg_catalog.btrim(p_reason), ''), app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Linha da aba Preços e PMC, numa gravação só: {price?, margin?, cost?} com o que mudou. Com custo e
-- preço conhecidos, a margem é a do preço (a digitada fica quando dá o mesmo preço).
CREATE FUNCTION app.save_product_price_row(p_product_id uuid, p_branch_id uuid, p_data jsonb, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product := app.lock_product(p_product_id);
  v_branch uuid := app.price_scope(v_product.economic_group_id, p_branch_id);
  v_current record;
  v_price numeric;
  v_margin numeric;
  v_cost numeric;
BEGIN
  IF NOT app.has_permission('products.price', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'save_product_price_row sem products.price.';
  END IF;
  IF p_data ? 'price' THEN
    IF (p_data ->> 'price') IS NULL THEN
      RAISE EXCEPTION 'O preço informado é inválido.' USING ERRCODE = 'FA613', DETAIL = 'Preço vazio.';
    END IF;
    PERFORM app.set_product_price(v_product.id, v_branch, (p_data ->> 'price')::numeric, p_reason);
  END IF;
  SELECT * INTO v_current FROM app.effective_pricing(v_product.id, v_branch);
  v_price := app.effective_price(v_product.id, v_branch);
  v_margin := CASE WHEN p_data ? 'margin' THEN (p_data ->> 'margin')::numeric ELSE v_current.margin_percent END;
  v_cost := CASE WHEN p_data ? 'cost' THEN (p_data ->> 'cost')::numeric ELSE v_current.reference_cost END;
  IF v_price > 0 AND v_cost > 0 AND app.price_for_margin(v_cost, v_margin) IS DISTINCT FROM v_price THEN
    v_margin := LEAST(GREATEST(pg_catalog.round((v_price - v_cost) / v_price * 100, 2), 0), 99.99);
  END IF;
  IF (v_margin, v_cost) IS DISTINCT FROM (v_current.margin_percent, v_current.reference_cost) THEN
    PERFORM app.set_product_pricing(v_product.id, v_branch, v_margin, v_cost, p_reason);
  ELSIF v_branch IS NULL AND p_data ? 'price' THEN
    PERFORM app.refresh_product_margins(v_product.id, NULLIF(pg_catalog.btrim(p_reason), ''));
  END IF;
END;
$$;

-- Filiais que praticam preço diferente do de todas: [{branch_id, branch_name, price}], por nome.
CREATE OR REPLACE FUNCTION app.price_exceptions(p_product_id uuid) RETURNS jsonb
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
   WHERE b.deleted_at IS NULL AND last.price IS NOT NULL AND last.price IS DISTINCT FROM app.network_price(p_product_id)
$$;

-- Entrada sem custo de referência no cadastro: o da entrada passa a valer. A margem não muda aqui: a
-- sugestão de preço da nota ainda compara com o custo de antes.
CREATE FUNCTION app.fill_reference_cost() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_current record;
BEGIN
  SELECT * INTO v_current FROM app.effective_pricing(NEW.product_id, NEW.branch_id);
  IF v_current.reference_cost IS NULL THEN
    SELECT * INTO v_current FROM app.effective_pricing(NEW.product_id, NULL);
    INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
    VALUES (NEW.economic_group_id, NEW.product_id, NULL, v_current.margin_percent, NEW.entry_cost, 'Custo da última entrada', app.current_user_id());
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER fill_reference_cost AFTER INSERT ON product_cost
  FOR EACH ROW WHEN (NEW.reversal_of IS NULL AND NEW.purchase_return_item_id IS NULL AND NEW.entry_cost > 0)
  EXECUTE FUNCTION app.fill_reference_cost();

-- Preço de uma linha da entrada (e da família de preço): vale para todas as filiais.
CREATE OR REPLACE FUNCTION app.apply_purchase_price_row(p_invoice purchase_invoice, p_row jsonb, p_price numeric, p_margin numeric, p_family boolean, p_close boolean)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = ''
AS $$
DECLARE
  v_product public.product;
  v_reason text := pg_catalog.format('Entrada NF-e %s série %s', p_invoice.number, p_invoice.series);
  v_cost numeric := (p_row ->> 'entry_cost')::numeric;
  v_target record;
  v_applied integer := 0;
BEGIN
  -- O produto da nota e, quando pedido, os da família de preço (menos os que têm PMC).
  FOR v_target IN
    SELECT (p_row ->> 'product_id')::uuid AS product_id, v_reason AS reason, true AS main
    UNION ALL
    SELECT o.id, v_reason || ' (família de preço)', false
      FROM public.product o
      JOIN public.branch b ON b.id = p_invoice.branch_id
     WHERE p_family AND o.price_family_id = (p_row #>> '{family,id}')::uuid
       AND o.id <> (p_row ->> 'product_id')::uuid AND o.deleted_at IS NULL
       AND app.effective_pmc(o.id, b.state, b.pmc_region) IS NULL
  LOOP
    IF v_target.main OR app.network_price(v_target.product_id) IS DISTINCT FROM p_price
       OR app.price_exceptions(v_target.product_id) <> '[]'::jsonb THEN
      PERFORM app.set_product_price(v_target.product_id, NULL, p_price, v_target.reason);
      v_applied := v_applied + 1;
    END IF;
  END LOOP;
  -- Custo e margem do cadastro, em todas as filiais: o custo da entrada e a margem escolhida (ou a que
  -- o preço dá).
  SELECT * INTO v_product FROM public.product p WHERE p.id = (p_row ->> 'product_id')::uuid;
  PERFORM app.write_product_pricing(v_product,
    COALESCE(p_margin, CASE WHEN p_price > v_cost THEN pg_catalog.round((p_price - v_cost) * 100 / p_price, 2) ELSE 0 END),
    v_cost, v_reason, true);
  RETURN v_applied;
END;
$$;

-- A mesma de 0355, com o preço e a margem de todas as filiais.
CREATE OR REPLACE FUNCTION app.purchase_price_rows(p_invoice_id uuid, p_product_ids uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int), '[]'::jsonb)
    FROM (
      SELECT pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
               'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
               'current_price', cur.price, 'network_price', pr.network,
               'exceptions', app.price_exceptions(p.id), 'margin_percent', m.margin_used, 'margin_source', m.source,
               'suggested_price', pr.suggested,
               'pmc', app.effective_pmc(p.id, b.state, b.pmc_region),
               'factory_price', app.effective_factory_price(p.id, b.state, b.pmc_region),
               'uses_pmc', p.uses_pmc,
               -- O que veio na nota: nome no XML, código de barras (o da nota ou, sem ele, o principal do
               -- produto), código no fornecedor e o fracionamento com que o item entrou no estoque.
               'xml_name', it.description,
               'barcode', COALESCE(it.barcode, it.tax_barcode, (
                 SELECT pb.code FROM public.product_barcode pb
                  WHERE pb.product_id = p.id AND pb.deleted_at IS NULL
                  ORDER BY pb.is_primary DESC, pb.created_at, pb.id LIMIT 1)),
               'supplier_code', it.supplier_code,
               'fraction', it.posted_fraction,
               'entered_at', entry.at,
               'promotions', app.product_promotions_at(p.id, b.id, entry.at),
               'decision', (
                 SELECT pg_catalog.jsonb_build_object(
                          'status', d.status, 'price', d.price, 'margin_percent', d.margin_percent, 'scheduled_for', d.scheduled_for,
                          'applied_at', d.applied_at, 'message', d.message, 'at', d.created_at,
                          'by', (SELECT u.name FROM public.user_account u WHERE u.id = d.user_id))
                   FROM public.purchase_price_decision d
                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL),
               -- Sem decisão e sem nada a mudar: a tela recolhe o produto e o preço de hoje fica. É o que está
               -- dentro do intervalo da estrutura ou o que não tem diferença (sem margem para sugerir, ou com a
               -- sugestão igual ao preço), com ou sem intervalo; vendido pelo custo ou abaixo, continua à vista.
               'price_range', CASE WHEN rg.price_min IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'min', rg.price_min, 'max', rg.price_max, 'category', rg.category_name) END,
               'in_range', COALESCE(
                 CASE WHEN COALESCE(pr.suggested, pr.network) = pr.network THEN pr.network > pc.entry_cost
                      ELSE pr.suggested - pr.network BETWEEN rg.price_min AND rg.price_max END
                 AND NOT EXISTS (SELECT 1 FROM public.purchase_price_decision d
                                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL), false),
               -- Só a identificação da família: os produtos dela vêm uma vez só, em app.purchase_price_family
               -- (repetidos em cada linha, o tamanho da resposta crescia com o quadrado da família).
               'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'id', g.id, 'name', g.name, 'key', g.id::text || ':' || b.id::text) END
             ) AS row_data
        FROM public.purchase_invoice i
        JOIN public.branch b ON b.id = i.branch_id
        JOIN public.purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL
        JOIN public.product p ON p.id = it.product_id
        JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
             AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
        LEFT JOIN public.product_group g ON g.id = p.price_family_id
        -- Data da entrada: o último lançamento da nota (a troca de fracionamento refaz o custo, não a data).
        CROSS JOIN LATERAL (
          SELECT COALESCE((SELECT pg_catalog.max(e.created_at) FROM public.purchase_invoice_event e
                            WHERE e.invoice_id = i.id AND e.kind = 'posted' AND e.deleted_at IS NULL), pc.created_at) AS at
        ) entry
        -- Preço e margem de hoje são os de todas as filiais (os da loja referência): é o que a nota muda.
        CROSS JOIN LATERAL (SELECT COALESCE(app.network_price(p.id), app.effective_price(p.id, b.id)) AS price) cur
        CROSS JOIN LATERAL (
          SELECT COALESCE(ep.margin_percent,
                          CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                               THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                 CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                      WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
            FROM app.effective_pricing(p.id, NULL) ep
        ) m
        CROSS JOIN LATERAL (
          SELECT app.price_for_margin(pc.entry_cost, m.margin_used) AS suggested, app.network_price(p.id) AS network
        ) pr
        LEFT JOIN LATERAL app.category_price_range(p.category_id) rg ON true
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         AND (p_product_ids IS NULL OR it.product_id = ANY (p_product_ids))
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;

-- A mesma de 0281, com o preço próprio das filiais.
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
  -- A venda da filial com preço próprio não diz o preço das outras: o dela só muda à mão.
  IF EXISTS (
    SELECT 1 FROM (SELECT pp.price FROM public.product_price pp
                    WHERE pp.product_id = NEW.product_id AND pp.branch_id = v_sale.branch_id AND pp.deleted_at IS NULL
                    ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) own
     WHERE own.price IS NOT NULL
  ) THEN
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
  IF v_current IS DISTINCT FROM v_price THEN
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason, imported_sale_id)
    VALUES (
      v_sale.economic_group_id, NEW.product_id, NULL, v_price,
      pg_catalog.format('NFC-e %s série %s de %s (%s)', v_sale.number, v_sale.series,
        pg_catalog.to_char(v_sale.emitted_at AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY HH24:MI'),
        COALESCE('era R$ ' || pg_catalog.replace(pg_catalog.to_char(v_current, 'FM999999990.00'), '.', ','), 'sem preço')),
      v_sale.id
    );
  END IF;
  -- O preço próprio digitado antes da nota se encerra; o digitado depois dela fica.
  INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
  SELECT last.economic_group_id, last.product_id, last.branch_id, NULL, pg_catalog.format('NFC-e %s série %s', v_sale.number, v_sale.series)
    FROM (SELECT DISTINCT ON (pp.branch_id) pp.* FROM public.product_price pp
           WHERE pp.product_id = NEW.product_id AND pp.branch_id IS NOT NULL AND pp.deleted_at IS NULL
           ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC) last
   WHERE last.price IS NOT NULL AND last.created_at <= v_sale.emitted_at;
  -- A margem acompanha o preço novo.
  PERFORM app.refresh_product_margins(NEW.product_id, 'Margem pelo preço da NFC-e importada');
  RETURN NULL;
END;
$function$;

-- A mesma de 0112, com a loja referência.
CREATE OR REPLACE FUNCTION app.product_pricing(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product;
  v_reference uuid;
BEGIN
  SELECT * INTO v_product FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF v_product.id IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage')) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  v_reference := app.price_reference_branch(v_product.economic_group_id);
  RETURN pg_catalog.jsonb_build_object(
    'reference_branch_id', v_reference,
    'can_edit', app.has_permission_anywhere('products.price'),
    'network', (SELECT pg_catalog.jsonb_build_object('margin_percent', pp.margin_percent, 'reference_cost', pp.reference_cost)
                  FROM public.product_pricing pp
                 WHERE pp.product_id = v_product.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
                 ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'branch_id', b.id, 'branch_name', b.name, 'margin_percent', ep.margin_percent, 'reference_cost', ep.reference_cost,
               'own', COALESCE((SELECT o.margin_percent IS NOT NULL OR o.reference_cost IS NOT NULL FROM public.product_pricing o
                                 WHERE o.product_id = v_product.id AND o.branch_id = b.id AND o.deleted_at IS NULL
                                 ORDER BY o.created_at DESC, o.id DESC LIMIT 1), false),
               -- Mudar a loja referência muda todas: precisa da permissão em todas.
               'can_edit', app.has_permission('products.price', NULLIF(b.id, v_reference)))
             ORDER BY b.name, b.id)
        FROM pg_catalog.unnest(app.allowed_branch_ids()) AS allowed(branch_id)
        JOIN public.branch b ON b.id = allowed.branch_id AND b.deleted_at IS NULL
        CROSS JOIN LATERAL app.effective_pricing(v_product.id, b.id) ep
    ), '[]'::jsonb),
    'history', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'created_at', pp.created_at, 'branch_name', b.name, 'margin_percent', pp.margin_percent,
               'reference_cost', pp.reference_cost, 'reason', pp.reason, 'user_name', u.name)
             ORDER BY pp.created_at DESC, pp.id DESC)
        FROM (SELECT * FROM public.product_pricing x
               WHERE x.product_id = v_product.id AND x.deleted_at IS NULL
                 AND (x.branch_id IS NULL OR x.branch_id = ANY (app.allowed_branch_ids()))
               ORDER BY x.created_at DESC, x.id DESC LIMIT 30) pp
        LEFT JOIN public.branch b ON b.id = pp.branch_id
        LEFT JOIN public.user_account u ON u.id = pp.user_id
    ), '[]'::jsonb));
END;
$$;

-- A mesma de 0260, sem "rede" nem "exceção".
CREATE OR REPLACE FUNCTION app.product_price_history(p_product_id uuid, p_since timestamptz)
RETURNS TABLE (
  occurred_at timestamptz, kind text, place text, before_value numeric, after_value numeric, origin text, author text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product;
  v_allowed uuid[] := app.allowed_branch_ids();
BEGIN
  SELECT * INTO v_product FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF v_product.id IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage')) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  RETURN QUERY
  WITH price AS (
    -- Preço de todas as filiais (sem filial) e o próprio da filial. Preço vazio é o fim do próprio: a
    -- filial passa ao de todas daquela hora, e é ele que aparece.
    SELECT pp.created_at, pp.id, pp.branch_id, COALESCE(pp.price, everyone.price) AS price, pp.reason, pp.updated_by,
           COALESCE(pg_catalog.lag(pp.price) OVER (PARTITION BY pp.branch_id ORDER BY pp.created_at, pp.id), everyone.price) AS before
      FROM public.product_price pp
      LEFT JOIN LATERAL (
        SELECT x.price FROM public.product_price x
         WHERE pp.branch_id IS NOT NULL AND x.product_id = pp.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pp.created_at, pp.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
     WHERE pp.product_id = v_product.id AND pp.deleted_at IS NULL
  ),
  pricing AS (
    SELECT pr.created_at, pr.id, pr.branch_id, COALESCE(pr.margin_percent, everyone.margin_percent) AS margin_percent,
           COALESCE(pr.reference_cost, everyone.reference_cost) AS reference_cost, pr.reason, pr.user_id,
           COALESCE(pg_catalog.lag(pr.margin_percent) OVER w, everyone.margin_percent) AS margin_before,
           COALESCE(pg_catalog.lag(pr.reference_cost) OVER w, everyone.reference_cost) AS cost_before
      FROM public.product_pricing pr
      LEFT JOIN LATERAL (
        SELECT x.margin_percent, x.reference_cost FROM public.product_pricing x
         WHERE pr.branch_id IS NOT NULL AND x.product_id = pr.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pr.created_at, pr.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
     WHERE pr.product_id = v_product.id AND pr.deleted_at IS NULL
    WINDOW w AS (PARTITION BY pr.branch_id ORDER BY pr.created_at, pr.id)
  ),
  pmc AS (
    SELECT x.created_at, x.id, x.state, x.pmc_region, x.value, x.source, x.updated_by,
           pg_catalog.lag(x.value) OVER (PARTITION BY x.state, x.pmc_region ORDER BY x.created_at, x.id) AS before
      FROM (
        SELECT pm.created_at, pm.id, pm.state, pm.pmc_region, pm.value, pm.source, pm.updated_by
          FROM public.product_pmc pm
         WHERE pm.product_id = v_product.id AND pm.deleted_at IS NULL
        UNION ALL
        SELECT cm.created_at, cm.id, cm.state, cm.pmc_region, cm.value, 'catalog', NULL
          FROM public.catalog_product_pmc cm
         WHERE cm.catalog_product_id = v_product.catalog_product_id AND cm.deleted_at IS NULL
      ) x
  ),
  cost AS (
    -- Só as filiais em que a pessoa vê compras. O custo muda por quatro caminhos: entrada da nota
    -- de compra, nota importada (estoque de outro sistema), estorno de uma delas e devolução ao
    -- fornecedor. Entrada é o que não é estorno nem devolução.
    SELECT pc.created_at, pc.id, pc.branch_id, pc.average_cost, pc.previous_cost, pc.entry_cost,
           pc.reversal_of IS NULL AND pc.purchase_return_item_id IS NULL AS is_entry,
           pc.reversal_of IS NOT NULL AS is_reversal,
           pc.purchase_return_item_id IS NOT NULL AS is_return,
           pc.imported_stock_item_id IS NOT NULL AS is_imported,
           COALESCE(i.number::text, n.number::text) AS note_number,
           COALESCE(i.emitter_name, n.party_name) AS note_party
      FROM public.product_cost pc
      LEFT JOIN public.purchase_invoice_item it ON it.id = pc.purchase_invoice_item_id
      LEFT JOIN public.purchase_invoice i ON i.id = it.invoice_id
      LEFT JOIN public.imported_stock_note_item ni ON ni.id = pc.imported_stock_item_id
      LEFT JOIN public.imported_stock_note n ON n.id = ni.note_id
     WHERE pc.product_id = v_product.id AND pc.deleted_at IS NULL
       AND pc.branch_id = ANY (v_allowed)
       AND (app.has_permission('purchases.view', pc.branch_id) OR app.has_permission('purchases.manage', pc.branch_id))
  ),
  purchase AS (
    -- Custo da compra: só as entradas, cada uma com o custo da entrada anterior na filial.
    SELECT c.*, pg_catalog.lag(c.entry_cost) OVER (PARTITION BY c.branch_id ORDER BY c.created_at, c.id) AS entry_before
      FROM cost c
     WHERE c.is_entry
  )
  SELECT e.occurred_at, e.kind, e.place, e.before_value, e.after_value, e.origin, e.author
    FROM (
      SELECT p.created_at AS occurred_at, p.id AS row_id, 'price'::text AS kind, COALESCE(b.name, 'Todas as filiais') AS place,
             p.before AS before_value, p.price AS after_value,
             p.reason AS origin,
             u.name AS author
        FROM price p
        LEFT JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.user_account u ON u.id = p.updated_by
       WHERE p.branch_id IS NULL OR (p.branch_id = ANY (v_allowed) AND p.price IS DISTINCT FROM p.before)
      UNION ALL
      SELECT r.created_at, r.id, 'margin', COALESCE(b.name, 'Todas as filiais'), r.margin_before, r.margin_percent, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.margin_percent IS DISTINCT FROM r.margin_before
      UNION ALL
      SELECT r.created_at, r.id, 'reference_cost', COALESCE(b.name, 'Todas as filiais'), r.cost_before, r.reference_cost, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.reference_cost IS DISTINCT FROM r.cost_before
      UNION ALL
      SELECT m.created_at, m.id, 'pmc', m.state || CASE WHEN m.pmc_region IS NULL THEN '' ELSE ' (' || m.pmc_region || ')' END,
             m.before, m.value,
             CASE m.source WHEN 'catalog' THEN 'Catálogo' WHEN 'invoice' THEN 'Nota de entrada' ELSE 'Digitado' END, u.name
        FROM pmc m
        LEFT JOIN public.user_account u ON u.id = m.updated_by
      UNION ALL
      SELECT c.created_at, c.id, 'purchase_cost', b.name, c.entry_before, c.entry_cost,
             CASE WHEN c.is_imported THEN 'Nota importada ' ELSE 'Nota ' END || COALESCE(c.note_number, '')
               || COALESCE(' — ' || c.note_party, ''), NULL
        FROM purchase c
        JOIN public.branch b ON b.id = c.branch_id
      UNION ALL
      SELECT c.created_at, c.id, 'average_cost', b.name, c.previous_cost, c.average_cost,
             CASE WHEN c.is_return THEN 'Devolução ao fornecedor da nota '
                  WHEN c.is_reversal THEN 'Estorno da nota '
                  WHEN c.is_imported THEN 'Nota importada '
                  ELSE 'Entrada da nota ' END || COALESCE(c.note_number, ''), NULL
        FROM cost c
        JOIN public.branch b ON b.id = c.branch_id
    ) e
   WHERE p_since IS NULL OR e.occurred_at >= p_since
   -- Mesma hora (mesma transação): o id, que cresce com o tempo, desempata.
   ORDER BY e.occurred_at DESC, e.row_id DESC, e.kind
   LIMIT 500;
END;
$$;

-- Custo de referência vazio nos produtos que já existem: em todas, o da última entrada da loja
-- referência (sem entrada nela, a última da rede); na filial com outra última entrada, o dela. Entrada
-- estornada não conta. A margem gravada e o preço não mudam.
CREATE FUNCTION app.fill_missing_reference_costs(p_group_id uuid DEFAULT NULL) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  WITH last AS MATERIALIZED (
    SELECT DISTINCT ON (pc.product_id, pc.branch_id)
           pc.economic_group_id, pc.product_id, pc.branch_id, pc.entry_cost, pc.created_at, b.price_reference
      FROM public.product_cost pc
      JOIN public.branch b ON b.id = pc.branch_id AND b.deleted_at IS NULL
      JOIN public.product p ON p.id = pc.product_id AND p.deleted_at IS NULL
     WHERE pc.deleted_at IS NULL AND pc.reversal_of IS NULL AND pc.purchase_return_item_id IS NULL AND pc.entry_cost > 0
       AND (p_group_id IS NULL OR pc.economic_group_id = p_group_id)
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
     ORDER BY pc.product_id, pc.branch_id, pc.created_at DESC, pc.id DESC
  ),
  everyone AS MATERIALIZED (
    SELECT pick.*, ep.margin_percent
      FROM (SELECT DISTINCT ON (l.product_id) l.* FROM last l
             ORDER BY l.product_id, l.price_reference DESC, l.created_at DESC) pick
      CROSS JOIN LATERAL app.effective_pricing(pick.product_id, NULL) ep
     WHERE ep.reference_cost IS NULL
  )
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason)
  SELECT e.economic_group_id, e.product_id, NULL, e.margin_percent, e.entry_cost, 'Custo da última entrada'
    FROM everyone e
  UNION ALL
  SELECT l.economic_group_id, l.product_id, l.branch_id, ep.margin_percent, l.entry_cost, 'Custo da última entrada'
    FROM everyone e
    JOIN last l ON l.product_id = e.product_id AND NOT l.price_reference AND l.entry_cost <> e.entry_cost
    CROSS JOIN LATERAL app.effective_pricing(l.product_id, l.branch_id) ep
   WHERE ep.reference_cost IS NULL
$$;

-- ---- Dados que já existem ----

-- Loja referência de cada rede: a primeira cadastrada. Nenhum preço praticado muda.
SELECT app.apply_price_reference(first.economic_group_id, first.id)
  FROM (SELECT DISTINCT ON (c.economic_group_id) c.economic_group_id, b.id
          FROM branch b JOIN company c ON c.id = b.company_id
         WHERE b.deleted_at IS NULL
         ORDER BY c.economic_group_id, b.created_at, b.id) first;

SELECT app.fill_missing_reference_costs();

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_price_reference(uuid), app.save_product_price_row(uuid, uuid, jsonb, text), app.effective_pricing(uuid, uuid)
TO farmaerp_app;
