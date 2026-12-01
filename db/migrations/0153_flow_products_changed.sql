-- Up Migration

-- Lista de produtos do Flow (contrato, seção 6) com o filtro de "alterados desde" (updated_since):
-- a lista do dia das etiquetas pede só o que mudou de preço, preço "de", nome, código de barras ou
-- unidade a partir de uma hora, e o que foi cadastrado depois dela.
--   * Preço e PMC já têm histórico (product_price, product_pmc e catalog_product_pmc só recebem
--     linhas novas). A hora da alteração é calculada por filial e só conta mudança de fato: gravar o
--     mesmo preço não conta, o preço da rede não conta na filial com exceção própria e a exceção de
--     uma filial não aparece nas outras.
--   * Nome, unidade e código de barras principal ficam no cadastro, sem histórico: um registro novo
--     (product_label_event), gravado por gatilho, guarda quando mudaram. A troca do item do Catálogo
--     (muda o PMC) já fica em product_catalog_event.
--   * Sem carga inicial: produto antigo sem registro usa a data de cadastro, então o primeiro pedido
--     depois da publicação não traz a filial inteira.
--   * Índices na data de cada origem, para o filtro não varrer as tabelas.

CREATE TABLE product_label_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- O que mudou no que vai na etiqueta: nome, unidade ou código de barras principal.
  field text NOT NULL CONSTRAINT product_label_event_field_check CHECK (field IN ('name', 'unit', 'barcode')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX product_label_event_changed_idx ON product_label_event (economic_group_id, created_at);
CREATE INDEX product_label_event_product_idx ON product_label_event (product_id, created_at DESC);
CALL app.apply_table_standard('public.product_label_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_label_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'product_id', 'field', 'deleted_at');
CREATE POLICY product_label_event_select ON product_label_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('products.view')
                  OR app.has_permission_anywhere('products.manage')));
CREATE VIEW v_product_label_event WITH (security_invoker = true) AS
  SELECT * FROM product_label_event WHERE deleted_at IS NULL;
GRANT SELECT ON product_label_event, v_product_label_event TO farmaerp_app;

-- Nome ou unidade que mudaram de fato.
CREATE FUNCTION app.log_product_label_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.display_name IS DISTINCT FROM OLD.display_name THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.id, 'name');
  END IF;
  IF NEW.unit IS DISTINCT FROM OLD.unit THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.id, 'unit');
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER log_label_change AFTER UPDATE OF display_name, unit ON product
  FOR EACH ROW EXECUTE FUNCTION app.log_product_label_change();

-- Código de barras principal que entrou, trocou ou saiu (o código em si não muda: é imutável).
CREATE FUNCTION app.log_product_barcode_label_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  was_primary boolean := TG_OP = 'UPDATE' AND OLD.is_primary AND OLD.deleted_at IS NULL;
  now_primary boolean := NEW.is_primary AND NEW.deleted_at IS NULL;
BEGIN
  IF now_primary IS DISTINCT FROM was_primary THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.product_id, 'barcode');
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER log_label_change AFTER INSERT OR UPDATE OF is_primary, deleted_at ON product_barcode
  FOR EACH ROW EXECUTE FUNCTION app.log_product_barcode_label_change();

-- Índices na data de cada origem do filtro.
CREATE INDEX product_price_changed_idx ON product_price (economic_group_id, created_at);
CREATE INDEX product_pmc_changed_idx ON product_pmc (economic_group_id, state, created_at);
CREATE INDEX catalog_product_pmc_changed_idx ON catalog_product_pmc (state, created_at);
CREATE INDEX product_catalog_event_changed_idx ON product_catalog_event (economic_group_id, occurred_at);

-- Última mudança de fato do preço efetivo da filial (a exceção da filial, senão o da rede) e o
-- preço que valia antes dela. Percorre o histórico na ordem (created_at, id), como effective_price.
CREATE FUNCTION app.flow_price_change(
  p_product_id uuid, p_branch_id uuid, OUT changed_at timestamptz, OUT previous_price numeric
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH history AS (
    SELECT pp.created_at, pp.id
      FROM public.product_price pp
     WHERE pp.product_id = p_product_id AND (pp.branch_id = p_branch_id OR pp.branch_id IS NULL) AND pp.deleted_at IS NULL
  ), timeline AS (
    SELECT h.created_at, h.id,
           COALESCE(
             (SELECT x.price FROM public.product_price x
               WHERE x.product_id = p_product_id AND x.branch_id = p_branch_id AND x.deleted_at IS NULL
                 AND (x.created_at, x.id) <= (h.created_at, h.id)
               ORDER BY x.created_at DESC, x.id DESC LIMIT 1),
             (SELECT x.price FROM public.product_price x
               WHERE x.product_id = p_product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
                 AND (x.created_at, x.id) <= (h.created_at, h.id)
               ORDER BY x.created_at DESC, x.id DESC LIMIT 1)
           ) AS price
      FROM history h
  ), marked AS (
    SELECT t.created_at, t.id, t.price,
           pg_catalog.lag(t.price) OVER (ORDER BY t.created_at, t.id) AS before,
           pg_catalog.row_number() OVER (ORDER BY t.created_at, t.id) AS n
      FROM timeline t
  )
  SELECT m.created_at, m.before
    FROM marked m
   WHERE m.n = 1 OR m.price IS DISTINCT FROM m.before
   ORDER BY m.created_at DESC, m.id DESC
   LIMIT 1
$$;

-- Última mudança de fato do PMC em vigor no estado e na região da filial (mesma regra de
-- effective_pmc: a região especial primeiro; sem ela, o estado).
CREATE FUNCTION app.flow_pmc_changed_at(p_product_id uuid, p_state text, p_region text) RETURNS timestamptz
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH candidates AS (
    SELECT pm.value, pm.pmc_region, pm.created_at, pm.id
      FROM public.product_pmc pm
     WHERE pm.product_id = p_product_id AND pm.state = p_state AND pm.deleted_at IS NULL
    UNION ALL
    SELECT cm.value, cm.pmc_region, cm.created_at, cm.id
      FROM public.catalog_product_pmc cm
      JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id
     WHERE p.id = p_product_id AND cm.state = p_state AND cm.deleted_at IS NULL
  ), relevant AS (
    SELECT * FROM candidates c WHERE c.pmc_region IS NOT DISTINCT FROM p_region OR c.pmc_region IS NULL
  ), timeline AS (
    SELECT e.created_at, e.id,
           (SELECT r.value FROM relevant r
             WHERE (r.created_at, r.id) <= (e.created_at, e.id)
             ORDER BY (r.pmc_region IS NOT DISTINCT FROM p_region) DESC, r.created_at DESC, r.id DESC
             LIMIT 1) AS value
      FROM relevant e
  ), marked AS (
    SELECT t.created_at, t.id, t.value,
           pg_catalog.lag(t.value) OVER (ORDER BY t.created_at, t.id) AS before,
           pg_catalog.row_number() OVER (ORDER BY t.created_at, t.id) AS n
      FROM timeline t
  )
  SELECT m.created_at
    FROM marked m
   WHERE m.n = 1 OR m.value IS DISTINCT FROM m.before
   ORDER BY m.created_at DESC, m.id DESC
   LIMIT 1
$$;

-- Hora da última alteração do produto na filial que entra no filtro (a maior entre o cadastro, o
-- preço, o PMC, o nome/unidade/código de barras e o vínculo com o Catálogo), mais a hora da última
-- mudança de preço e o preço de antes dela.
CREATE FUNCTION app.flow_product_change(
  p_product_id uuid, p_branch_id uuid, p_state text, p_region text, p_created_at timestamptz,
  OUT changed_at timestamptz, OUT price_changed_at timestamptz, OUT previous_price numeric
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT GREATEST(
           p_created_at, pc.changed_at, app.flow_pmc_changed_at(p_product_id, p_state, p_region),
           (SELECT e.created_at FROM public.product_label_event e
             WHERE e.product_id = p_product_id AND e.deleted_at IS NULL
             ORDER BY e.created_at DESC LIMIT 1),
           (SELECT e.occurred_at FROM public.product_catalog_event e
             WHERE e.product_id = p_product_id AND e.deleted_at IS NULL AND e.kind IN ('linked', 'changed', 'unlinked')
             ORDER BY e.occurred_at DESC LIMIT 1)
         ),
         pc.changed_at, pc.previous_price
    FROM (SELECT NULL) AS one
    LEFT JOIN LATERAL app.flow_price_change(p_product_id, p_branch_id) AS pc ON true
$$;

-- A lista ganha o filtro (p_since) e dois campos: updated_at (a última alteração que entra no
-- filtro) e previous_price (o preço antes da última mudança de preço; com o filtro, só quando essa
-- mudança caiu dentro do período). O tipo de retorno muda: a função é recriada.
DROP FUNCTION app.flow_products(uuid, bigint, integer);
CREATE FUNCTION app.flow_products(p_branch_id uuid, p_after bigint, p_limit integer, p_since timestamptz DEFAULT NULL)
RETURNS TABLE (
  code bigint, barcode text, name text, price text, list_price text, unit text, category text,
  stock text, manufacturer text, active_ingredient text, updated_at timestamptz, previous_price text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  b public.branch;
  group_id uuid;
  fee_product uuid;
  changed uuid[];
BEGIN
  PERFORM app.require_flow_worker();
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1001 OR p_after < 0 OR p_since = 'infinity' OR p_since = '-infinity' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = pg_catalog.format('flow_products: limit %s, after %s, since %s.', p_limit, p_after, p_since);
  END IF;
  SELECT * INTO b FROM public.branch WHERE id = p_branch_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  SELECT c.economic_group_id INTO group_id FROM public.company c WHERE c.id = b.company_id;
  SELECT s.fee_product_id INTO fee_product FROM public.delivery_setting s
   WHERE s.economic_group_id = group_id AND s.deleted_at IS NULL;

  -- Com o filtro: os produtos que podem ter mudado, pelos índices de data. A hora exata, por
  -- filial, é conferida abaixo. O produto cadastrado depois da hora entra pelo preço: sem preço ele
  -- não vai para a lista, e o primeiro preço sempre é gravado depois do cadastro.
  IF p_since IS NOT NULL THEN
    changed := ARRAY(
      SELECT pp.product_id FROM public.product_price pp
       WHERE pp.economic_group_id = group_id AND pp.created_at >= p_since AND pp.deleted_at IS NULL
         AND (pp.branch_id IS NULL OR pp.branch_id = b.id)
      UNION
      SELECT pm.product_id FROM public.product_pmc pm
       WHERE pm.economic_group_id = group_id AND pm.state = b.state AND pm.created_at >= p_since AND pm.deleted_at IS NULL
      UNION
      SELECT p.id FROM public.catalog_product_pmc cm
        JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id AND p.economic_group_id = group_id
       WHERE cm.state = b.state AND cm.created_at >= p_since AND cm.deleted_at IS NULL
      UNION
      SELECT e.product_id FROM public.product_label_event e
       WHERE e.economic_group_id = group_id AND e.created_at >= p_since AND e.deleted_at IS NULL
      UNION
      SELECT e.product_id FROM public.product_catalog_event e
       WHERE e.economic_group_id = group_id AND e.occurred_at >= p_since AND e.deleted_at IS NULL
         AND e.kind IN ('linked', 'changed', 'unlinked')
    );
  END IF;

  -- A hora da alteração custa uma volta no histórico por produto: sem o filtro, é calculada só
  -- para os produtos da página (depois do LIMIT); com ele, também para conferir os candidatos.
  RETURN QUERY
  SELECT q.code, q.barcode, q.name, q.price::text,
         CASE WHEN q.pmc > q.price THEN q.pmc::text END,
         q.unit, q.category, pg_catalog.trim_scale(q.stock)::text, q.manufacturer, q.active_ingredient,
         ch.changed_at,
         CASE WHEN ch.price_changed_at >= COALESCE(p_since, '-infinity') THEN ch.previous_price::text END
    FROM (
      SELECT r.*
        FROM (
          SELECT p.id, p.code, pb.code AS barcode, p.display_name AS name,
                 app.effective_price(p.id, b.id) AS price,
                 app.effective_pmc(p.id, b.state, b.pmc_region) AS pmc,
                 p.unit,
                 COALESCE(c2.name, c1.name, c0.name) AS category,
                 app.branch_stock_quantity(p.id, b.id) AS stock,
                 COALESCE(m.name, p.own_manufacturer) AS manufacturer,
                 cp.active_ingredient,
                 p.created_at
            FROM (
              -- Sem o filtro, a filial inteira; com ele, só os candidatos (pela chave primária).
              SELECT x.* FROM public.product x WHERE p_since IS NULL AND x.economic_group_id = group_id
              UNION ALL
              SELECT x.* FROM public.product x WHERE p_since IS NOT NULL AND x.id = ANY (changed)
            ) AS p
            JOIN public.product_branch_status s
              ON s.product_id = p.id AND s.branch_id = b.id AND s.deleted_at IS NULL AND s.status = 'active'
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
            LEFT JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND pb.deleted_at IS NULL
            LEFT JOIN public.product_category c0 ON c0.id = p.category_id AND c0.deleted_at IS NULL
            LEFT JOIN public.product_category c1 ON c1.id = c0.parent_id AND c1.deleted_at IS NULL
            LEFT JOIN public.product_category c2 ON c2.id = c1.parent_id AND c2.deleted_at IS NULL
           WHERE p.economic_group_id = group_id
             AND p.deleted_at IS NULL
             AND NOT p.online_sale_blocked
             AND p.kind = 'resale'
             AND cp.controlled_class IS NULL
             AND p.id IS DISTINCT FROM fee_product
             AND p.code > COALESCE(p_after, 0)
        ) AS r
       WHERE r.price IS NOT NULL
         AND (p_since IS NULL
              OR (app.flow_product_change(r.id, b.id, b.state, b.pmc_region, r.created_at)).changed_at >= p_since)
       ORDER BY r.code
       LIMIT p_limit
    ) AS q
    CROSS JOIN LATERAL app.flow_product_change(q.id, b.id, b.state, b.pmc_region, q.created_at) AS ch
   ORDER BY q.code;
END;
$$;

REVOKE ALL ON FUNCTION app.flow_products(uuid, bigint, integer, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_products(uuid, bigint, integer, timestamptz) TO farmaerp_app;
