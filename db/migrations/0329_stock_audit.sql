-- Up Migration

-- Dias padrão do estoque mínimo e máximo da rede (pedido de 24/12): ficam gravados e toda subcategoria
-- nova já nasce com eles. Departamento e categoria não têm dias: quem tem é a subcategoria.
CREATE TABLE stock_coverage_default (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  a_min_days smallint NOT NULL,
  a_max_days smallint NOT NULL,
  b_min_days smallint NOT NULL,
  b_max_days smallint NOT NULL,
  c_min_days smallint NOT NULL,
  c_max_days smallint NOT NULL,
  d_min_days smallint NOT NULL,
  d_max_days smallint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT stock_coverage_default_days_check CHECK (
    a_min_days BETWEEN 1 AND a_max_days AND a_max_days <= 365
    AND b_min_days BETWEEN 1 AND b_max_days AND b_max_days <= 365
    AND c_min_days BETWEEN 1 AND c_max_days AND c_max_days <= 365
    AND d_min_days BETWEEN 1 AND d_max_days AND d_max_days <= 365)
);
CREATE UNIQUE INDEX stock_coverage_default_group_key ON stock_coverage_default (economic_group_id) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.stock_coverage_default');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON stock_coverage_default
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY stock_coverage_default_select ON stock_coverage_default FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_stock_coverage_default WITH (security_invoker = true) AS
  SELECT * FROM stock_coverage_default WHERE deleted_at IS NULL;
GRANT SELECT ON stock_coverage_default, v_stock_coverage_default TO farmaerp_app;

-- Os dias padrão do grupo; sem cadastro, os de sempre.
CREATE FUNCTION app.stock_coverage_default(p_group_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT pg_catalog.jsonb_build_object(
             'aMin', d.a_min_days, 'aMax', d.a_max_days, 'bMin', d.b_min_days, 'bMax', d.b_max_days,
             'cMin', d.c_min_days, 'cMax', d.c_max_days, 'dMin', d.d_min_days, 'dMax', d.d_max_days)
      FROM public.stock_coverage_default d WHERE d.economic_group_id = p_group_id AND d.deleted_at IS NULL
  ), '{"aMin":5,"aMax":10,"bMin":8,"bMax":15,"cMin":10,"cMax":20,"dMin":18,"dMax":35}'::jsonb)
$$;

-- Grava o padrão da rede. Não muda as subcategorias que já existem.
CREATE FUNCTION app.set_stock_coverage_default(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  days smallint[];
BEGIN
  PERFORM app.require_stock_coverage_manage(NULL);
  days := app.stock_coverage_days(p_data);
  INSERT INTO public.stock_coverage_default (economic_group_id, a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days)
  VALUES (group_id, days[1], days[2], days[3], days[4], days[5], days[6], days[7], days[8])
  ON CONFLICT (economic_group_id) WHERE deleted_at IS NULL DO UPDATE
     SET a_min_days = EXCLUDED.a_min_days, a_max_days = EXCLUDED.a_max_days, b_min_days = EXCLUDED.b_min_days,
         b_max_days = EXCLUDED.b_max_days, c_min_days = EXCLUDED.c_min_days, c_max_days = EXCLUDED.c_max_days,
         d_min_days = EXCLUDED.d_min_days, d_max_days = EXCLUDED.d_max_days;
END;
$$;

-- Subcategoria nova, por qualquer caminho (tela, planilha, importação): já nasce com os dias padrão. Só na
-- criação: quem tirar os dias depois não os vê voltar.
CREATE FUNCTION app.give_category_default_coverage() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  days smallint[] := app.stock_coverage_days(app.stock_coverage_default(NEW.economic_group_id));
BEGIN
  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id, a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days)
  VALUES (NEW.economic_group_id, NULL, NEW.id, days[1], days[2], days[3], days[4], days[5], days[6], days[7], days[8]);
  RETURN NULL;
END;
$$;
CREATE TRIGGER give_default_coverage AFTER INSERT ON product_category
  FOR EACH ROW WHEN (NEW.level = 3 AND NEW.deleted_at IS NULL) EXECUTE FUNCTION app.give_category_default_coverage();

-- A lista da 0219 com o padrão gravado; "Preencher as vazias" sem dias informados usa o padrão da rede.
CREATE OR REPLACE FUNCTION app.stock_coverage_rules(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
BEGIN
  IF p_branch_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Dias de cobertura sem products.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'canManageGroup', app.has_permission('products.abc_manage'),
    'canManageBranch', app.has_permission('products.abc_manage', p_branch_id),
    'standard', app.stock_coverage_default(group_id),
    'rules', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'categoryId', sub.id, 'path', dep.name || ' › ' || cat.name || ' › ' || sub.name,
               'group', CASE WHEN g.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'aMin', g.a_min_days, 'aMax', g.a_max_days, 'bMin', g.b_min_days, 'bMax', g.b_max_days,
                 'cMin', g.c_min_days, 'cMax', g.c_max_days, 'dMin', g.d_min_days, 'dMax', g.d_max_days) END,
               'branch', CASE WHEN b.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'aMin', b.a_min_days, 'aMax', b.a_max_days, 'bMin', b.b_min_days, 'bMax', b.b_max_days,
                 'cMin', b.c_min_days, 'cMax', b.c_max_days, 'dMin', b.d_min_days, 'dMax', b.d_max_days) END)
             ORDER BY dep.name, cat.name, sub.name, sub.id)
        FROM public.product_category sub
        JOIN public.product_category cat ON cat.id = sub.parent_id
        JOIN public.product_category dep ON dep.id = cat.parent_id
        LEFT JOIN public.stock_coverage_rule g ON g.category_id = sub.id AND g.branch_id IS NULL AND g.deleted_at IS NULL
        LEFT JOIN public.stock_coverage_rule b ON b.category_id = sub.id AND b.branch_id = p_branch_id AND b.deleted_at IS NULL
       WHERE sub.level = 3 AND sub.deleted_at IS NULL AND sub.economic_group_id = group_id
    ), '[]'::jsonb)
  );
END;
$$;
CREATE OR REPLACE FUNCTION app.fill_stock_coverage_rules(p_data jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  days smallint[];
  filled integer;
BEGIN
  PERFORM app.require_stock_coverage_manage(NULL);
  days := app.stock_coverage_days(COALESCE(NULLIF(p_data, 'null'::jsonb), app.stock_coverage_default(group_id)));
  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id,
    a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days)
  SELECT group_id, NULL, sub.id, days[1], days[2], days[3], days[4], days[5], days[6], days[7], days[8]
    FROM public.product_category sub
   WHERE sub.level = 3 AND sub.deleted_at IS NULL AND sub.economic_group_id = group_id
     AND NOT EXISTS (SELECT 1 FROM public.stock_coverage_rule r
                      WHERE r.category_id = sub.id AND r.branch_id IS NULL AND r.deleted_at IS NULL);
  GET DIAGNOSTICS filled = ROW_COUNT;
  RETURN filled;
END;
$$;
-- Mesclagem: a função da 0246; a subcategoria criada na mescla fica com os dias da que sai.
CREATE OR REPLACE FUNCTION app.registry_merge_category(p_source uuid, p_target uuid, p_user uuid) RETURNS void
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
      -- A subcategoria nova nasce com os dias padrão; aqui valem os da que sai, copiados logo adiante.
      UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
       WHERE category_id = twin AND deleted_at IS NULL;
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
-- Histórico da média limpa (por mês, como na conta): passa a ser gravado a partir de agora.
ALTER TABLE product_stock_level_event ADD COLUMN from_average numeric(16, 4), ADD COLUMN to_average numeric(16, 4);
DROP TRIGGER block_immutable_columns ON product_stock_level_event;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_stock_level_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'from_minimum', 'from_maximum', 'to_minimum', 'to_maximum', 'reason', 'occurred_at',
    'from_financing', 'to_financing', 'from_facing', 'to_facing',
    'from_financing_until', 'to_financing_until', 'from_facing_until', 'to_facing_until', 'from_average', 'to_average');
CREATE OR REPLACE VIEW v_product_stock_level_event WITH (security_invoker = true) AS SELECT * FROM product_stock_level_event WHERE deleted_at IS NULL;

-- Gravação do mínimo e máximo: a função da 0220 com a média no histórico.
CREATE OR REPLACE FUNCTION app.stock_minmax_apply(p_branch_id uuid, p_at timestamptz, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  result jsonb;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.stock_minmax_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL) THEN
    INSERT INTO public.stock_minmax_setting (economic_group_id, branch_id) VALUES (group_id, p_branch_id);
  END IF;
  WITH ch AS MATERIALIZED (
    SELECT * FROM app.stock_minmax_changes(p_branch_id, p_at)
  ), updated AS (
    UPDATE public.product_stock_level l
       SET calculated_minimum = ch.new_minimum, calculated_maximum = ch.new_maximum, average = ch.average, curve = ch.curve,
           min_days = ch.min_days, max_days = ch.max_days, calculated_at = p_at,
           minimum = CASE WHEN l.locked THEN l.minimum ELSE ch.new_minimum END,
           maximum = CASE WHEN l.locked THEN l.maximum ELSE ch.new_maximum END
      FROM ch WHERE l.id = ch.level_id
    RETURNING 1
  ), inserted AS (
    INSERT INTO public.product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, calculated_minimum,
                                            calculated_maximum, average, curve, min_days, max_days, calculated_at)
    SELECT group_id, p_branch_id, ch.product_id, ch.new_minimum, ch.new_maximum, ch.new_minimum, ch.new_maximum,
           ch.average, ch.curve, ch.min_days, ch.max_days, p_at
      FROM ch WHERE ch.level_id IS NULL AND ch.new_minimum IS NOT NULL
    RETURNING 1
  ), logged AS (
    INSERT INTO public.product_stock_level_event (economic_group_id, branch_id, product_id, from_minimum, from_maximum,
                                                  to_minimum, to_maximum, from_average, to_average, reason, occurred_at)
    SELECT group_id, p_branch_id, ch.product_id, ch.old_minimum, ch.old_maximum,
           CASE WHEN ch.change IN ('new', 'removed', 'up', 'down') THEN ch.new_minimum ELSE ch.old_minimum END,
           CASE WHEN ch.change IN ('new', 'removed', 'up', 'down') THEN ch.new_maximum ELSE ch.old_maximum END,
           l.average, ch.average, p_reason, p_at
      FROM ch
      LEFT JOIN public.product_stock_level l ON l.id = ch.level_id
     WHERE ch.change IN ('new', 'removed', 'up', 'down')
        -- Só a média mudou: registra quando a média por dia muda nas duas casas que a tela mostra.
        OR (ch.level_id IS NOT NULL
            AND pg_catalog.round(l.average / 30, 2) IS DISTINCT FROM pg_catalog.round(pg_catalog.round(ch.average, 4) / 30, 2))
    RETURNING 1
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM ch WHERE ch.new_minimum IS NOT NULL),
    'changed', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change IN ('new', 'removed', 'up', 'down')),
    'new', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'new'),
    'removed', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'removed'),
    'up', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'up'),
    'down', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'down'),
    'locked', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'locked'),
    'touched', (SELECT pg_catalog.count(*) FROM updated) + (SELECT pg_catalog.count(*) FROM inserted)
  ) - 'touched' INTO result;
  UPDATE public.stock_minmax_setting s SET last_run_at = p_at WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
  RETURN result;
END;
$$;
-- Cadastro do produto: a função da 0328 com a média da curva, para a filial que ainda não tem a média limpa.
DROP FUNCTION app.product_stock_levels(uuid);
CREATE FUNCTION app.product_stock_levels(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, minimum integer, maximum integer, locked boolean, calculated_minimum integer,
  calculated_maximum integer, average numeric, curve text, min_days smallint, max_days smallint, calculated_at timestamptz,
  stock numeric, can_manage boolean, history jsonb, financing integer, facing integer,
  abc_curve text, financing_until text, facing_until text, financing_expired boolean, facing_expired boolean,
  curve_average numeric
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(l.minimum, 0), COALESCE(l.maximum, 0), COALESCE(l.locked, false), l.calculated_minimum, l.calculated_maximum,
         l.average, l.curve, l.min_days, l.max_days, l.calculated_at,
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = b.id AND sb.product_id = p.id AND sb.deleted_at IS NULL),
         app.has_permission('products.abc_manage', b.id),
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'fromMinimum', e.from_minimum, 'fromMaximum', e.from_maximum, 'toMinimum', e.to_minimum,
                    'toMaximum', e.to_maximum, 'reason', e.reason, 'occurredAt', e.occurred_at,
                    'fromFinancing', e.from_financing, 'toFinancing', e.to_financing, 'fromFacing', e.from_facing, 'toFacing', e.to_facing,
                    'fromFinancingUntil', e.from_financing_until, 'toFinancingUntil', e.to_financing_until,
                    'fromFacingUntil', e.from_facing_until, 'toFacingUntil', e.to_facing_until)
                    ORDER BY e.occurred_at DESC, e.id DESC)
             FROM (SELECT * FROM public.product_stock_level_event e
                    WHERE e.product_id = p.id AND e.branch_id = b.id AND e.deleted_at IS NULL
                      AND (e.reason IN ('lock', 'unlock', 'shelf') OR e.from_minimum IS DISTINCT FROM e.to_minimum
                           OR e.from_maximum IS DISTINCT FROM e.to_maximum)
                    ORDER BY e.occurred_at DESC, e.id DESC LIMIT 10) e), '[]'::jsonb),
         COALESCE(l.financing, 0), COALESCE(l.facing, 0), pa.curve,
         pg_catalog.to_char(l.financing_until, 'YYYY-MM-DD'), pg_catalog.to_char(l.facing_until, 'YYYY-MM-DD'),
         COALESCE(l.financing_until < (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date, false), COALESCE(l.facing_until < (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date, false),
         pa.monthly_average
    FROM public.product p
    JOIN public.branch b ON b.deleted_at IS NULL
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p.economic_group_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = b.id AND l.product_id = p.id AND l.deleted_at IS NULL
    LEFT JOIN public.product_abc pa ON pa.branch_id = b.id AND pa.product_id = p.id AND pa.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND app.has_permission('products.view', b.id)
   ORDER BY b.name, b.id
$$;
-- Auditoria do estoque do produto: uma linha por campo que mudou, da mais recente para a mais antiga. Roda
-- com as permissões de quem pergunta (RLS): só as filiais em que a pessoa vê os produtos. A média sai por dia.
CREATE FUNCTION app.product_stock_audit(
  p_product_id uuid, p_branch_id uuid DEFAULT NULL, p_type text DEFAULT NULL, p_offset integer DEFAULT 0, p_limit integer DEFAULT 50
) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH changes AS MATERIALIZED (
    SELECT e.id, e.branch_id, e.occurred_at, e.reason, e.updated_by, x.ord, x.type, x.field, x.old_value, x.new_value
      FROM public.product_stock_level_event e
     CROSS JOIN LATERAL (VALUES
       (1, 'minimum', 'minimum', pg_catalog.to_jsonb(e.from_minimum), pg_catalog.to_jsonb(e.to_minimum)),
       (2, 'maximum', 'maximum', pg_catalog.to_jsonb(e.from_maximum), pg_catalog.to_jsonb(e.to_maximum)),
       (3, 'average', 'average', pg_catalog.to_jsonb(pg_catalog.round(e.from_average / 30, 2)), pg_catalog.to_jsonb(pg_catalog.round(e.to_average / 30, 2))),
       (4, 'facing', 'facing', pg_catalog.to_jsonb(e.from_facing), pg_catalog.to_jsonb(e.to_facing)),
       (5, 'facing', 'facing_until', pg_catalog.to_jsonb(e.from_facing_until), pg_catalog.to_jsonb(e.to_facing_until)),
       (6, 'financing', 'financing', pg_catalog.to_jsonb(e.from_financing), pg_catalog.to_jsonb(e.to_financing)),
       (7, 'financing', 'financing_until', pg_catalog.to_jsonb(e.from_financing_until), pg_catalog.to_jsonb(e.to_financing_until)),
       (8, 'lock', 'lock', pg_catalog.to_jsonb(e.reason = 'unlock'), pg_catalog.to_jsonb(CASE WHEN e.reason IN ('lock', 'unlock') THEN e.reason = 'lock' ELSE false END))
     ) AS x (ord, type, field, old_value, new_value)
     WHERE e.product_id = p_product_id AND e.deleted_at IS NULL AND (p_branch_id IS NULL OR e.branch_id = p_branch_id)
       AND x.old_value IS DISTINCT FROM x.new_value
    UNION ALL
    SELECT c.id, c.branch_id, c.occurred_at, 'curve', c.updated_by, 0, 'curve', 'curve', pg_catalog.to_jsonb(c.from_curve), pg_catalog.to_jsonb(c.to_curve)
      FROM public.product_abc_event c
     WHERE c.product_id = p_product_id AND c.deleted_at IS NULL AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
  ), found AS (
    SELECT * FROM changes WHERE p_type IS NULL OR type = p_type
  ), page AS (
    SELECT * FROM found ORDER BY occurred_at DESC, id DESC, ord
    OFFSET GREATEST(COALESCE(p_offset, 0), 0) LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM found),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'field', g.field, 'from', g.old_value, 'to', g.new_value, 'reason', g.reason,
               'branch_name', b.name, 'occurred_at', g.occurred_at, 'author', u.name)
             ORDER BY g.occurred_at DESC, g.id DESC, g.ord)
        FROM page g
        JOIN public.branch b ON b.id = g.branch_id
        LEFT JOIN public.user_account u ON u.id = g.updated_by), '[]'::jsonb))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_stock_coverage_default(jsonb), app.product_stock_levels(uuid),
  app.product_stock_audit(uuid, uuid, text, integer, integer) TO farmaerp_app;
