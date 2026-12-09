-- Up Migration

-- Mesclagem de cadastros (pedido de 08/12/2026): juntar departamentos, categorias, subcategorias,
-- grupos de comissão, de preço e famílias de preço, grupos de clientes e fabricantes próprios
-- repetidos num só. Quem fica recebe tudo o que apontava para os outros, e os outros saem (exclusão
-- lógica). A retaguarda mostra antes quantos produtos, clientes, regras e descontos mudam.
--
--   1. Só se juntam cadastros do mesmo tipo (e do mesmo nível, nas categorias) e do mesmo grupo.
--   2. Categoria: as filhas da que sai vão para a filha de mesmo nome da que fica (criada se não
--      existir), e assim até a subcategoria. O pai de uma categoria não muda no banco, por isso a
--      filha "vai" sendo juntada a outra, e não trocando de pai.
--   3. Regras de preço e descontos guardam o alvo sem mudar: a ativa ganha uma cópia apontando para
--      quem fica, e a antiga sai. A curva ABC e a cobertura de estoque da categoria que sai só são
--      copiadas quando a que fica não tem a sua na mesma filial.
--   4. Fabricante: só o fabricante próprio (texto dos produtos sem vínculo com o Catálogo). Os
--      fabricantes do Catálogo são compartilhados entre os clientes e não se mesclam aqui.
--   5. Cada mesclagem fica registrada em registry_merge, e cada linha alterada já cai na auditoria
--      (audit_row). Produtos, regras, descontos e clientes descem de novo aos PDVs pelos gatilhos
--      que já existem.
--   6. Permissão nova products.merge, sem perfil por padrão.

INSERT INTO permission (code, module, name) VALUES
  ('products.merge', 'Produtos', 'Mesclar cadastros repetidos (departamentos, categorias, grupos e fabricantes)');

CREATE TABLE registry_merge (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  kind text NOT NULL CONSTRAINT registry_merge_kind_check CHECK (kind IN (
    'department', 'category', 'subcategory', 'commission', 'pricing', 'price_family', 'customer_group', 'manufacturer')),
  kept_id uuid,
  kept_name text NOT NULL,
  merged jsonb NOT NULL CONSTRAINT registry_merge_merged_check CHECK (pg_catalog.jsonb_typeof(merged) = 'array'),
  counts jsonb NOT NULL CONSTRAINT registry_merge_counts_check CHECK (pg_catalog.jsonb_typeof(counts) = 'object'),
  merged_by uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX registry_merge_economic_group_id_idx ON registry_merge (economic_group_id, created_at DESC);
CREATE INDEX registry_merge_merged_by_idx ON registry_merge (merged_by);
CALL app.apply_table_standard('public.registry_merge');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON registry_merge
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'kind', 'kept_id', 'kept_name', 'merged', 'counts', 'merged_by');
CREATE POLICY registry_merge_select ON registry_merge FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_registry_merge WITH (security_invoker = true) AS
  SELECT * FROM registry_merge WHERE deleted_at IS NULL;
GRANT SELECT ON registry_merge, v_registry_merge TO farmaerp_app;

-- Grupo de quem pode mesclar.
CREATE FUNCTION app.require_registry_merge() RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.permission_group('products.merge');
BEGIN
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Mesclagem sem products.merge.';
  END IF;
  RETURN group_id;
END;
$$;

-- Nível da categoria e tipo do grupo de produtos, pelo tipo da mesclagem.
CREATE FUNCTION app.registry_merge_level(p_kind text) RETURNS smallint
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_kind WHEN 'department' THEN 1 WHEN 'category' THEN 2 WHEN 'subcategory' THEN 3 END::smallint
$$;

-- Copia as regras de preço e os descontos vigentes que apontam para p_source (na coluna p_column) para
-- p_target, e tira os antigos. Devolve quantas regras e quantos descontos foram copiados.
CREATE FUNCTION app.registry_merge_rules(p_column text, p_source uuid, p_target uuid, p_user uuid)
RETURNS integer[]
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[];
  rules integer := 0;
  discounts integer := 0;
  overlay jsonb;
BEGIN
  overlay := pg_catalog.jsonb_build_object(
    p_column, p_target, 'created_at', pg_catalog.now(), 'updated_at', pg_catalog.now(), 'deleted_at', NULL,
    'version', 1, 'updated_by', p_user, 'trace_id', NULL);

  IF p_column IN ('category_id', 'product_group_id') THEN
    EXECUTE pg_catalog.format(
      'SELECT pg_catalog.array_agg(r.id ORDER BY r.id) FROM public.product_rule r WHERE r.%I = $1 AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())', p_column)
      INTO ids USING p_source;
    IF ids IS NOT NULL THEN
      UPDATE public.product_rule SET deleted_at = pg_catalog.now(), updated_by = p_user WHERE id = ANY (ids);
      INSERT INTO public.product_rule
      SELECT (pg_catalog.jsonb_populate_record(NULL::public.product_rule,
               pg_catalog.to_jsonb(r) || overlay || pg_catalog.jsonb_build_object('id', pg_catalog.uuidv7()))).*
        FROM public.product_rule r WHERE r.id = ANY (ids) ORDER BY r.id;
      rules := pg_catalog.cardinality(ids);
    END IF;
  END IF;

  ids := NULL;
  EXECUTE pg_catalog.format(
    'SELECT pg_catalog.array_agg(r.id ORDER BY r.id) FROM public.discount_rule r WHERE r.%I = $1 AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())', p_column)
    INTO ids USING p_source;
  IF ids IS NOT NULL THEN
    -- O cupom não se repete entre descontos ativos: o antigo sai antes de a cópia entrar.
    UPDATE public.discount_rule SET deleted_at = pg_catalog.now(), updated_by = p_user WHERE id = ANY (ids);
    INSERT INTO public.discount_rule
    SELECT (pg_catalog.jsonb_populate_record(NULL::public.discount_rule,
             pg_catalog.to_jsonb(r) || overlay || pg_catalog.jsonb_build_object('id', pg_catalog.uuidv7()))).*
      FROM public.discount_rule r WHERE r.id = ANY (ids) ORDER BY r.id;
    discounts := pg_catalog.cardinality(ids);
  END IF;
  RETURN ARRAY[rules, discounts];
END;
$$;

-- Junta a categoria p_source em p_target (mesmo nível e grupo), com as filhas.
CREATE FUNCTION app.registry_merge_category(p_source uuid, p_target uuid, p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product_category;
  child public.product_category;
  twin uuid;
BEGIN
  SELECT * INTO target FROM public.product_category WHERE id = p_target;

  FOR child IN
    SELECT * FROM public.product_category c WHERE c.parent_id = p_source AND c.deleted_at IS NULL ORDER BY c.id
  LOOP
    SELECT c.id INTO twin FROM public.product_category c
     WHERE c.parent_id = p_target AND c.deleted_at IS NULL AND pg_catalog.lower(c.name) = pg_catalog.lower(child.name);
    IF twin IS NULL THEN
      INSERT INTO public.product_category (economic_group_id, parent_id, level, name, updated_by)
      VALUES (target.economic_group_id, p_target, child.level, child.name, p_user)
      RETURNING id INTO twin;
    END IF;
    PERFORM app.registry_merge_category(child.id, twin, p_user);
    twin := NULL;
  END LOOP;

  -- Todos os produtos, também os excluídos, para os relatórios antigos acharem a categoria que ficou.
  UPDATE public.product SET category_id = p_target, updated_by = p_user WHERE category_id = p_source;
  PERFORM app.registry_merge_rules('category_id', p_source, p_target, p_user);

  -- Curva ABC e cobertura de estoque por categoria: a da que fica vale; sem ela, vai a da que sai.
  INSERT INTO public.product_abc_category_rule (economic_group_id, branch_id, category_id, a_min, b_min, c_min, d_min, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min, r.b_min, r.c_min, r.d_min, p_user
    FROM public.product_abc_category_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.product_abc_category_rule t
                      WHERE t.category_id = p_target AND t.branch_id = r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.product_abc_category_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id, a_min_days, a_max_days, b_min_days,
    b_max_days, c_min_days, c_max_days, d_min_days, d_max_days, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min_days, r.a_max_days, r.b_min_days, r.b_max_days,
         r.c_min_days, r.c_max_days, r.d_min_days, r.d_max_days, p_user
    FROM public.stock_coverage_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.stock_coverage_rule t
                      WHERE t.category_id = p_target AND t.branch_id IS NOT DISTINCT FROM r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  UPDATE public.product_category SET deleted_at = pg_catalog.now(), updated_by = p_user WHERE id = p_source;
END;
$$;

-- Cadastros que podem ser mesclados, de um tipo, com quantos produtos (ou clientes) usam cada um.
CREATE FUNCTION app.registry_merge_options(p_kind text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  v_level smallint := app.registry_merge_level(p_kind);
BEGIN
  IF v_level IS NOT NULL THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'name', c.name,
               'path', pg_catalog.concat_ws(' › ', g.name, pa.name, c.name),
               'uses', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.category_id = c.id AND p.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(pg_catalog.concat_ws(' › ', g.name, pa.name, c.name)))
        FROM public.product_category c
        LEFT JOIN public.product_category pa ON pa.id = c.parent_id
        LEFT JOIN public.product_category g ON g.id = pa.parent_id
       WHERE c.economic_group_id = group_id AND c.level = v_level AND c.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind IN ('commission', 'pricing', 'price_family') THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'name', g.name, 'path', g.name,
               'uses', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.deleted_at IS NULL
                         AND g.id = CASE p_kind WHEN 'commission' THEN p.commission_group_id
                                                WHEN 'pricing' THEN p.pricing_group_id ELSE p.price_family_id END))
             ORDER BY pg_catalog.lower(g.name))
        FROM public.product_group g
       WHERE g.economic_group_id = group_id AND g.kind = p_kind AND g.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind = 'customer_group' THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'name', g.name, 'path', g.name,
               'uses', (SELECT pg_catalog.count(*) FROM public.customer c WHERE c.customer_group_id = g.id AND c.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(g.name))
        FROM public.customer_group g
       WHERE g.economic_group_id = group_id AND g.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind = 'manufacturer' THEN
    -- Fabricante próprio: o nome é a chave (sem diferença de maiúsculas e espaços nas pontas).
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', m.name, 'name', m.name, 'path', m.name, 'uses', m.uses)
             ORDER BY pg_catalog.lower(m.name))
        FROM (SELECT pg_catalog.min(pg_catalog.btrim(p.own_manufacturer)) AS name, pg_catalog.count(*) AS uses
                FROM public.product p
               WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL
                 AND pg_catalog.btrim(COALESCE(p.own_manufacturer, '')) <> ''
               GROUP BY pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer))) m), '[]'::jsonb);
  END IF;
  RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
    USING ERRCODE = 'FA300', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
END;
$$;

-- Confere a escolha (tipo, quem fica e quem sai) e trava os cadastros. Devolve os nomes:
-- {kept: nome, merged: [{id, name}]}. Para o fabricante, o id é o próprio nome.
CREATE FUNCTION app.registry_merge_check(p_kind text, p_keep text, p_remove text[], p_lock boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  v_level smallint := app.registry_merge_level(p_kind);
  keep_id uuid;
  remove_ids uuid[];
  kept text;
  merged jsonb;
  found integer;
BEGIN
  IF p_keep IS NULL OR p_remove IS NULL OR pg_catalog.cardinality(p_remove) = 0 OR pg_catalog.cardinality(p_remove) > 200
     OR p_kind IS NULL OR p_kind NOT IN ('department', 'category', 'subcategory', 'commission', 'pricing', 'price_family',
                                         'customer_group', 'manufacturer') THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'Escolha vazia ou tipo desconhecido.';
  END IF;

  IF p_kind = 'manufacturer' THEN
    IF EXISTS (SELECT 1 FROM pg_catalog.unnest(p_remove) r(name)
                WHERE pg_catalog.btrim(COALESCE(r.name, '')) = '' OR pg_catalog.lower(pg_catalog.btrim(r.name)) = pg_catalog.lower(pg_catalog.btrim(p_keep)))
       OR pg_catalog.btrim(p_keep) = '' OR pg_catalog.char_length(p_keep) > 120 THEN
      RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
        USING ERRCODE = 'FA300', DETAIL = 'Fabricante repetido ou vazio.';
    END IF;
    IF p_lock THEN
      PERFORM 1 FROM public.product p
        WHERE p.economic_group_id = group_id AND p.catalog_product_id IS NULL AND p.deleted_at IS NULL
          AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
            SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r)
        ORDER BY p.id FOR UPDATE;
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'kept', pg_catalog.btrim(p_keep),
      'merged', (SELECT pg_catalog.jsonb_agg(DISTINCT pg_catalog.jsonb_build_object('id', pg_catalog.btrim(r), 'name', pg_catalog.btrim(r)))
                   FROM pg_catalog.unnest(p_remove) r));
  END IF;

  BEGIN
    keep_id := p_keep::uuid;
    remove_ids := ARRAY(SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r);
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'Identificador inválido.';
  END;
  IF keep_id = ANY (remove_ids) OR pg_catalog.array_position(remove_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'O que fica também está na lista dos que saem.';
  END IF;

  IF v_level IS NOT NULL THEN
    IF p_lock THEN
      PERFORM 1 FROM public.product_category c WHERE c.id = keep_id OR c.id = ANY (remove_ids) ORDER BY c.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.product_category c
     WHERE (c.id = keep_id OR c.id = ANY (remove_ids)) AND c.economic_group_id = group_id
       AND c.level = v_level AND c.deleted_at IS NULL;
    SELECT c.name INTO kept FROM public.product_category c WHERE c.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.id, 'name', c.name) ORDER BY c.id) INTO merged
      FROM public.product_category c WHERE c.id = ANY (remove_ids);
  ELSIF p_kind = 'customer_group' THEN
    IF p_lock THEN
      PERFORM 1 FROM public.customer_group g WHERE g.id = keep_id OR g.id = ANY (remove_ids) ORDER BY g.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.customer_group g
     WHERE (g.id = keep_id OR g.id = ANY (remove_ids)) AND g.economic_group_id = group_id AND g.deleted_at IS NULL;
    SELECT g.name INTO kept FROM public.customer_group g WHERE g.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name) ORDER BY g.id) INTO merged
      FROM public.customer_group g WHERE g.id = ANY (remove_ids);
  ELSE
    IF p_lock THEN
      PERFORM 1 FROM public.product_group g WHERE g.id = keep_id OR g.id = ANY (remove_ids) ORDER BY g.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.product_group g
     WHERE (g.id = keep_id OR g.id = ANY (remove_ids)) AND g.economic_group_id = group_id
       AND g.kind = p_kind AND g.deleted_at IS NULL;
    SELECT g.name INTO kept FROM public.product_group g WHERE g.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name) ORDER BY g.id) INTO merged
      FROM public.product_group g WHERE g.id = ANY (remove_ids);
  END IF;
  IF found <> pg_catalog.cardinality(remove_ids) + 1 THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = pg_catalog.format('%s de %s encontrados do tipo %s.', found, pg_catalog.cardinality(remove_ids) + 1, p_kind);
  END IF;
  RETURN pg_catalog.jsonb_build_object('kept', kept, 'merged', merged);
END;
$$;

-- O que muda se a mesclagem for confirmada: produtos, clientes, regras de preço, descontos e
-- categorias filhas. Só lê.
CREATE FUNCTION app.registry_merge_preview(p_kind text, p_keep text, p_remove text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  names jsonb := app.registry_merge_check(p_kind, p_keep, p_remove, false);
  ids uuid[];
  tree uuid[];
BEGIN
  IF p_kind = 'manufacturer' THEN
    RETURN names || pg_catalog.jsonb_build_object(
      'products', (SELECT pg_catalog.count(*) FROM public.product p
                    WHERE p.economic_group_id = app.current_user_group() AND p.catalog_product_id IS NULL AND p.deleted_at IS NULL
                      AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
                        SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r)),
      'customers', 0, 'rules', 0, 'discounts', 0, 'children', 0);
  END IF;
  ids := ARRAY(SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r);
  IF app.registry_merge_level(p_kind) IS NOT NULL THEN
    -- As que saem e todas as filhas delas.
    WITH RECURSIVE t AS (
      SELECT c.id FROM public.product_category c WHERE c.id = ANY (ids)
      UNION ALL
      SELECT c.id FROM public.product_category c JOIN t ON c.parent_id = t.id WHERE c.deleted_at IS NULL
    ) SELECT pg_catalog.array_agg(t.id) INTO tree FROM t;
    RETURN names || pg_catalog.jsonb_build_object(
      'products', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.category_id = ANY (tree) AND p.deleted_at IS NULL),
      'customers', 0,
      'rules', (SELECT pg_catalog.count(*) FROM public.product_rule r WHERE r.category_id = ANY (tree) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.category_id = ANY (tree) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'children', pg_catalog.cardinality(tree) - pg_catalog.cardinality(ids));
  ELSIF p_kind = 'customer_group' THEN
    RETURN names || pg_catalog.jsonb_build_object(
      'products', 0,
      'customers', (SELECT pg_catalog.count(*) FROM public.customer c WHERE c.customer_group_id = ANY (ids) AND c.deleted_at IS NULL),
      'rules', 0,
      'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.customer_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'children', 0);
  END IF;
  RETURN names || pg_catalog.jsonb_build_object(
    'products', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.deleted_at IS NULL
                  AND CASE p_kind WHEN 'commission' THEN p.commission_group_id
                                  WHEN 'pricing' THEN p.pricing_group_id ELSE p.price_family_id END = ANY (ids)),
    'customers', 0,
    'rules', (SELECT pg_catalog.count(*) FROM public.product_rule r WHERE r.product_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
    'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.product_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
    'children', 0);
END;
$$;

-- Mescla: quem fica recebe tudo dos que saem, os que saem são excluídos (lógico) e a mesclagem fica
-- registrada. Devolve o que mudou, como a prévia.
CREATE FUNCTION app.merge_registries(p_kind text, p_keep text, p_remove text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  me uuid := app.current_user_id();
  names jsonb := app.registry_merge_check(p_kind, p_keep, p_remove, true);
  counts jsonb := app.registry_merge_preview(p_kind, p_keep, p_remove) - 'kept' - 'merged';
  keep_id uuid;
  source uuid;
  sub integer[];
  column_name text;
BEGIN
  IF p_kind = 'manufacturer' THEN
    UPDATE public.product p SET own_manufacturer = pg_catalog.btrim(p_keep), updated_by = me
     WHERE p.economic_group_id = group_id AND p.catalog_product_id IS NULL
       AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
         SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r);
  ELSE
    keep_id := p_keep::uuid;
    FOR source IN SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r ORDER BY 1 LOOP
      IF app.registry_merge_level(p_kind) IS NOT NULL THEN
        PERFORM app.registry_merge_category(source, keep_id, me);
      ELSIF p_kind = 'customer_group' THEN
        UPDATE public.customer SET customer_group_id = keep_id, updated_by = me WHERE customer_group_id = source;
        sub := app.registry_merge_rules('customer_group_id', source, keep_id, me);
        UPDATE public.customer_group SET deleted_at = pg_catalog.now(), updated_by = me WHERE id = source;
      ELSE
        column_name := CASE p_kind WHEN 'commission' THEN 'commission_group_id'
                                   WHEN 'pricing' THEN 'pricing_group_id' ELSE 'price_family_id' END;
        EXECUTE pg_catalog.format('UPDATE public.product SET %1$I = $1, updated_by = $2 WHERE %1$I = $3', column_name)
          USING keep_id, me, source;
        sub := app.registry_merge_rules('product_group_id', source, keep_id, me);
        UPDATE public.product_group SET deleted_at = pg_catalog.now(), updated_by = me WHERE id = source;
      END IF;
    END LOOP;
  END IF;

  INSERT INTO public.registry_merge (economic_group_id, kind, kept_id, kept_name, merged, counts, merged_by, updated_by)
  VALUES (group_id, p_kind, keep_id, names ->> 'kept', COALESCE(names -> 'merged', '[]'::jsonb), counts, me, me);
  RETURN names || counts;
END;
$$;

-- Últimas mesclagens do grupo, para a tela.
CREATE FUNCTION app.registry_merge_history() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', m.id, 'kind', m.kind, 'kept_name', m.kept_name, 'merged', m.merged, 'counts', m.counts,
           'merged_by', u.name, 'merged_at', m.created_at) ORDER BY m.created_at DESC), '[]'::jsonb)
    FROM (SELECT * FROM public.registry_merge r
           WHERE r.economic_group_id = app.require_registry_merge() AND r.deleted_at IS NULL
           ORDER BY r.created_at DESC LIMIT 50) m
    JOIN public.user_account u ON u.id = m.merged_by
$$;

REVOKE ALL ON FUNCTION app.registry_merge_rules(text, uuid, uuid, uuid), app.registry_merge_category(uuid, uuid, uuid),
  app.registry_merge_check(text, text, text[], boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.registry_merge_options(text), app.registry_merge_preview(text, text, text[]),
  app.merge_registries(text, text, text[]), app.registry_merge_history() TO farmaerp_app;
