-- Etiquetas (entrega 1): modelos de etiqueta do grupo, montados na retaguarda.
-- O modelo guarda a folha (tamanho, margens, colunas, linhas, tamanho da etiqueta e espaço entre
-- elas, tudo em milímetros) e os elementos da etiqueta: texto fixo, campo do cadastro do produto ou
-- do desconto, imagem enviada, código de barras, linha e retângulo.
-- Quem monta: labels.manage. Quem vê (e, na entrega seguinte, imprime): products.view.

INSERT INTO permission (code, module, name) VALUES
  ('labels.manage', 'Produtos', 'Criar e alterar os modelos de etiqueta');

-- Perfis que já alteram o cadastro de produtos passam a montar etiquetas.
INSERT INTO role_permission (role_id, permission_id)
SELECT DISTINCT rp.role_id, p.id
  FROM role_permission rp
  JOIN permission base ON base.id = rp.permission_id AND base.code = 'products.manage'
  JOIN role r ON r.id = rp.role_id AND r.deleted_at IS NULL AND r.system_key IS NULL
 CROSS JOIN permission p
 WHERE rp.deleted_at IS NULL AND p.code = 'labels.manage'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = rp.role_id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- Imagem usada nas etiquetas (logo, selo de oferta). A mesma imagem (mesmo resumo) entra uma vez só.
CREATE TABLE label_image (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  name text NOT NULL CONSTRAINT label_image_name_check CHECK (btrim(name) = name AND length(name) BETWEEN 1 AND 80),
  mime text NOT NULL CONSTRAINT label_image_mime_check CHECK (mime IN ('image/jpeg', 'image/png', 'image/webp')),
  sha256 text NOT NULL CONSTRAINT label_image_sha256_check CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  content bytea NOT NULL CONSTRAINT label_image_content_check CHECK (
    octet_length(content) BETWEEN 64 AND 1048576 AND CASE mime
      WHEN 'image/jpeg' THEN substring(content FROM 1 FOR 3) = '\xffd8ff'::bytea
      WHEN 'image/png' THEN substring(content FROM 1 FOR 8) = '\x89504e470d0a1a0a'::bytea
      WHEN 'image/webp' THEN substring(content FROM 1 FOR 4) = '\x52494646'::bytea
                         AND substring(content FROM 9 FOR 4) = '\x57454250'::bytea
      ELSE false END),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX label_image_sha256_key ON label_image (economic_group_id, sha256) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.label_image');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON label_image
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'mime', 'sha256', 'content');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY label_image_select ON label_image FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_label_image WITH (security_invoker = true) AS SELECT * FROM label_image WHERE deleted_at IS NULL;

-- Modelo de etiqueta. Medidas em milímetros; elements é a lista dos elementos, já conferida.
CREATE TABLE label_template (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  name text NOT NULL CONSTRAINT label_template_name_check CHECK (btrim(name) = name AND length(name) BETWEEN 1 AND 60),
  page_width numeric(7,2) NOT NULL CONSTRAINT label_template_page_width_check CHECK (page_width BETWEEN 10 AND 1000),
  page_height numeric(7,2) NOT NULL CONSTRAINT label_template_page_height_check CHECK (page_height BETWEEN 10 AND 2000),
  margin_top numeric(7,2) NOT NULL DEFAULT 0 CONSTRAINT label_template_margin_top_check CHECK (margin_top BETWEEN 0 AND 500),
  margin_left numeric(7,2) NOT NULL DEFAULT 0 CONSTRAINT label_template_margin_left_check CHECK (margin_left BETWEEN 0 AND 500),
  columns smallint NOT NULL DEFAULT 1 CONSTRAINT label_template_columns_check CHECK (columns BETWEEN 1 AND 30),
  rows smallint NOT NULL DEFAULT 1 CONSTRAINT label_template_rows_check CHECK (rows BETWEEN 1 AND 100),
  label_width numeric(7,2) NOT NULL CONSTRAINT label_template_label_width_check CHECK (label_width BETWEEN 5 AND 1000),
  label_height numeric(7,2) NOT NULL CONSTRAINT label_template_label_height_check CHECK (label_height BETWEEN 5 AND 2000),
  gap_x numeric(7,2) NOT NULL DEFAULT 0 CONSTRAINT label_template_gap_x_check CHECK (gap_x BETWEEN 0 AND 200),
  gap_y numeric(7,2) NOT NULL DEFAULT 0 CONSTRAINT label_template_gap_y_check CHECK (gap_y BETWEEN 0 AND 200),
  elements jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT label_template_elements_check CHECK (
    jsonb_typeof(elements) = 'array' AND jsonb_array_length(elements) <= 80),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- As etiquetas, com as margens e os espaços, cabem na folha (meio milímetro de folga).
  CONSTRAINT label_template_fit_check CHECK (
    margin_left + columns * label_width + (columns - 1) * gap_x <= page_width + 0.5
    AND margin_top + rows * label_height + (rows - 1) * gap_y <= page_height + 0.5)
);
CREATE UNIQUE INDEX label_template_name_key ON label_template (economic_group_id, lower(name)) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.label_template');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON label_template
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY label_template_select ON label_template FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_label_template WITH (security_invoker = true) AS SELECT * FROM label_template WHERE deleted_at IS NULL;

-- Campos que a etiqueta pode mostrar: do produto e do desconto.
CREATE FUNCTION app.label_fields() RETURNS text[]
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT ARRAY['product.name', 'product.code', 'product.barcode', 'product.manufacturer', 'product.group', 'product.ncm',
               'product.unit', 'product.price', 'discount.price', 'discount.percent', 'discount.min_quantity',
               'discount.valid_until']
$$;

-- Confere um elemento e devolve só o que o sistema conhece (o resto é descartado); nulo quando é inválido.
--   type: text | field | image | barcode | line | rect. x, y, w, h em mm, dentro da etiqueta.
--   text: text (até 200). field: field (um dos campos), prefix e suffix (até 30).
--   texto e campo: fontSize (pt, 3 a 300), font, bold, italic, align; campo de preço: smallCents.
--   image: imageId (imagem do grupo). line e rect: stroke (espessura em mm, 0,1 a 5).
CREATE FUNCTION app.label_element(p_element jsonb, p_width numeric, p_height numeric, p_group_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_type text := p_element ->> 'type';
  v_key text;
  v_result jsonb;
BEGIN
  IF pg_catalog.jsonb_typeof(p_element) IS DISTINCT FROM 'object'
     OR v_type IS NULL OR v_type NOT IN ('text', 'field', 'image', 'barcode', 'line', 'rect') THEN
    RETURN NULL;
  END IF;
  FOREACH v_key IN ARRAY ARRAY['x', 'y', 'w', 'h'] LOOP
    IF pg_catalog.jsonb_typeof(p_element -> v_key) IS DISTINCT FROM 'number' THEN
      RETURN NULL;
    END IF;
  END LOOP;
  IF (p_element ->> 'x')::numeric < 0 OR (p_element ->> 'y')::numeric < 0
     OR (p_element ->> 'w')::numeric < 0.1 OR (p_element ->> 'h')::numeric < 0.1
     OR (p_element ->> 'x')::numeric + (p_element ->> 'w')::numeric > p_width + 0.05
     OR (p_element ->> 'y')::numeric + (p_element ->> 'h')::numeric > p_height + 0.05 THEN
    RETURN NULL;
  END IF;
  v_result := pg_catalog.jsonb_build_object(
    'type', v_type,
    'x', pg_catalog.round((p_element ->> 'x')::numeric, 2), 'y', pg_catalog.round((p_element ->> 'y')::numeric, 2),
    'w', pg_catalog.round((p_element ->> 'w')::numeric, 2), 'h', pg_catalog.round((p_element ->> 'h')::numeric, 2));
  IF v_type IN ('text', 'field') THEN
    IF (p_element ? 'fontSize' AND (pg_catalog.jsonb_typeof(p_element -> 'fontSize') <> 'number'
                                    OR (p_element ->> 'fontSize')::numeric NOT BETWEEN 3 AND 300))
       OR (p_element ? 'font' AND COALESCE(p_element ->> 'font', '') NOT IN ('sans', 'serif', 'mono', 'condensed'))
       OR (p_element ? 'align' AND COALESCE(p_element ->> 'align', '') NOT IN ('left', 'center', 'right'))
       OR (p_element ? 'bold' AND pg_catalog.jsonb_typeof(p_element -> 'bold') <> 'boolean')
       OR (p_element ? 'italic' AND pg_catalog.jsonb_typeof(p_element -> 'italic') <> 'boolean') THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object(
      'fontSize', pg_catalog.round(COALESCE((p_element ->> 'fontSize')::numeric, 10), 1),
      'font', COALESCE(p_element ->> 'font', 'sans'), 'align', COALESCE(p_element ->> 'align', 'left'),
      'bold', COALESCE((p_element ->> 'bold')::boolean, false), 'italic', COALESCE((p_element ->> 'italic')::boolean, false));
  END IF;
  IF v_type = 'text' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'text') IS DISTINCT FROM 'string'
       OR pg_catalog.length(p_element ->> 'text') NOT BETWEEN 1 AND 200 THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('text', p_element ->> 'text');
  ELSIF v_type = 'field' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'field') IS DISTINCT FROM 'string'
       OR NOT ((p_element ->> 'field') = ANY (app.label_fields()))
       OR (p_element ? 'prefix' AND (pg_catalog.jsonb_typeof(p_element -> 'prefix') <> 'string' OR pg_catalog.length(p_element ->> 'prefix') > 30))
       OR (p_element ? 'suffix' AND (pg_catalog.jsonb_typeof(p_element -> 'suffix') <> 'string' OR pg_catalog.length(p_element ->> 'suffix') > 30))
       OR (p_element ? 'smallCents' AND pg_catalog.jsonb_typeof(p_element -> 'smallCents') <> 'boolean') THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object(
      'field', p_element ->> 'field', 'prefix', COALESCE(p_element ->> 'prefix', ''), 'suffix', COALESCE(p_element ->> 'suffix', ''),
      'smallCents', COALESCE((p_element ->> 'smallCents')::boolean, false));
  ELSIF v_type = 'image' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'imageId') IS DISTINCT FROM 'string'
       OR (p_element ->> 'imageId') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR NOT EXISTS (SELECT 1 FROM public.label_image i
                       WHERE i.id = (p_element ->> 'imageId')::uuid AND i.economic_group_id = p_group_id AND i.deleted_at IS NULL) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('imageId', p_element ->> 'imageId');
  ELSIF v_type IN ('line', 'rect') THEN
    IF p_element ? 'stroke' AND (pg_catalog.jsonb_typeof(p_element -> 'stroke') <> 'number'
                                 OR (p_element ->> 'stroke')::numeric NOT BETWEEN 0.1 AND 5) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('stroke', pg_catalog.round(COALESCE((p_element ->> 'stroke')::numeric, 0.3), 2));
  END IF;
  RETURN v_result;
END;
$$;

-- Lista para a tela: os modelos e as imagens do grupo, e se quem consulta pode alterar.
CREATE FUNCTION app.label_templates() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
BEGIN
  IF v_group IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('labels.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Modelos de etiqueta sem products.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_manage', app.has_permission_anywhere('labels.manage'),
    'fields', pg_catalog.to_jsonb(app.label_fields()),
    'templates', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'name', t.name, 'page_width', t.page_width, 'page_height', t.page_height,
               'margin_top', t.margin_top, 'margin_left', t.margin_left, 'columns', t.columns, 'rows', t.rows,
               'label_width', t.label_width, 'label_height', t.label_height, 'gap_x', t.gap_x, 'gap_y', t.gap_y,
               'elements', t.elements, 'is_active', t.is_active, 'updated_at', t.updated_at)
             ORDER BY t.is_active DESC, pg_catalog.lower(t.name))
        FROM public.label_template t WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL), '[]'::jsonb),
    'images', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', i.id, 'name', i.name, 'sha256', i.sha256)
             ORDER BY pg_catalog.lower(i.name), i.id)
        FROM public.label_image i WHERE i.economic_group_id = v_group AND i.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Cria (p_id nulo) ou altera um modelo. p_data: name, pageWidth, pageHeight, marginTop, marginLeft,
-- columns, rows, labelWidth, labelHeight, gapX, gapY, elements (a lista completa) e isActive.
CREATE FUNCTION app.save_label_template(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_name text := pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_data ->> 'name', ''), '\s+', ' ', 'g'));
  v_key text;
  v_n jsonb := '{}'::jsonb;
  v_value numeric;
  v_elements jsonb := '[]'::jsonb;
  v_element jsonb;
  v_clean jsonb;
  v_id uuid;
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('labels.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Modelo de etiqueta sem labels.manage.';
  END IF;
  IF p_id IS NOT NULL THEN
    PERFORM 1 FROM public.label_template t
      WHERE t.id = p_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('label_template %s.', p_id);
    END IF;
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR pg_catalog.length(v_name) NOT BETWEEN 1 AND 60
     OR (p_data ? 'isActive' AND pg_catalog.jsonb_typeof(p_data -> 'isActive') <> 'boolean')
     OR pg_catalog.jsonb_typeof(COALESCE(p_data -> 'elements', '[]'::jsonb)) <> 'array'
     OR pg_catalog.jsonb_array_length(COALESCE(p_data -> 'elements', '[]'::jsonb)) > 80 THEN
    RAISE EXCEPTION 'Os dados do modelo de etiqueta são inválidos.' USING ERRCODE = 'FA348', DETAIL = 'Nome, situação ou lista de elementos.';
  END IF;
  -- Medidas: número, dentro da faixa de cada coluna (as mesmas dos CHECK da tabela).
  FOR v_key, v_value IN
    SELECT k, CASE WHEN pg_catalog.jsonb_typeof(p_data -> k) = 'number' THEN (p_data ->> k)::numeric END
      FROM pg_catalog.unnest(ARRAY['pageWidth', 'pageHeight', 'marginTop', 'marginLeft', 'columns', 'rows',
                                   'labelWidth', 'labelHeight', 'gapX', 'gapY']) AS k
  LOOP
    IF v_value IS NULL OR v_value > 5000 OR v_value < 0
       OR (v_key IN ('columns', 'rows') AND v_value <> pg_catalog.trunc(v_value)) THEN
      RAISE EXCEPTION 'Os dados do modelo de etiqueta são inválidos.' USING ERRCODE = 'FA348', DETAIL = pg_catalog.format('Medida %s.', v_key);
    END IF;
    v_n := v_n || pg_catalog.jsonb_build_object(v_key, pg_catalog.round(v_value, 2));
  END LOOP;
  IF (v_n ->> 'pageWidth')::numeric NOT BETWEEN 10 AND 1000 OR (v_n ->> 'pageHeight')::numeric NOT BETWEEN 10 AND 2000
     OR (v_n ->> 'marginTop')::numeric > 500 OR (v_n ->> 'marginLeft')::numeric > 500
     OR (v_n ->> 'columns')::numeric NOT BETWEEN 1 AND 30 OR (v_n ->> 'rows')::numeric NOT BETWEEN 1 AND 100
     OR (v_n ->> 'labelWidth')::numeric NOT BETWEEN 5 AND 1000 OR (v_n ->> 'labelHeight')::numeric NOT BETWEEN 5 AND 2000
     OR (v_n ->> 'gapX')::numeric > 200 OR (v_n ->> 'gapY')::numeric > 200 THEN
    RAISE EXCEPTION 'Os dados do modelo de etiqueta são inválidos.' USING ERRCODE = 'FA348', DETAIL = 'Medida fora da faixa.';
  END IF;
  IF (v_n ->> 'marginLeft')::numeric + (v_n ->> 'columns')::numeric * (v_n ->> 'labelWidth')::numeric
       + ((v_n ->> 'columns')::numeric - 1) * (v_n ->> 'gapX')::numeric > (v_n ->> 'pageWidth')::numeric + 0.5
     OR (v_n ->> 'marginTop')::numeric + (v_n ->> 'rows')::numeric * (v_n ->> 'labelHeight')::numeric
       + ((v_n ->> 'rows')::numeric - 1) * (v_n ->> 'gapY')::numeric > (v_n ->> 'pageHeight')::numeric + 0.5 THEN
    RAISE EXCEPTION 'As etiquetas não cabem na folha.' USING ERRCODE = 'FA350', DETAIL = 'Margens, colunas, linhas e espaços passam do tamanho da folha.';
  END IF;
  FOR v_element IN SELECT e FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'elements', '[]'::jsonb)) AS e LOOP
    v_clean := app.label_element(v_element, (v_n ->> 'labelWidth')::numeric, (v_n ->> 'labelHeight')::numeric, v_group);
    IF v_clean IS NULL THEN
      RAISE EXCEPTION 'Os dados do modelo de etiqueta são inválidos.' USING ERRCODE = 'FA348',
        DETAIL = pg_catalog.format('Elemento %s inválido ou fora da etiqueta.', pg_catalog.jsonb_array_length(v_elements) + 1);
    END IF;
    v_elements := v_elements || pg_catalog.jsonb_build_array(v_clean);
  END LOOP;
  IF EXISTS (SELECT 1 FROM public.label_template t
              WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL
                AND pg_catalog.lower(t.name) = pg_catalog.lower(v_name) AND t.id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'Já existe um modelo de etiqueta com este nome.' USING ERRCODE = 'FA349', DETAIL = 'Nome repetido no grupo.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.label_template
      (economic_group_id, name, page_width, page_height, margin_top, margin_left, columns, rows, label_width, label_height,
       gap_x, gap_y, elements, is_active)
    VALUES (v_group, v_name, (v_n ->> 'pageWidth')::numeric, (v_n ->> 'pageHeight')::numeric, (v_n ->> 'marginTop')::numeric,
            (v_n ->> 'marginLeft')::numeric, (v_n ->> 'columns')::numeric, (v_n ->> 'rows')::numeric,
            (v_n ->> 'labelWidth')::numeric, (v_n ->> 'labelHeight')::numeric, (v_n ->> 'gapX')::numeric, (v_n ->> 'gapY')::numeric,
            v_elements, COALESCE((p_data ->> 'isActive')::boolean, true))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.label_template t
       SET name = v_name, page_width = (v_n ->> 'pageWidth')::numeric, page_height = (v_n ->> 'pageHeight')::numeric,
           margin_top = (v_n ->> 'marginTop')::numeric, margin_left = (v_n ->> 'marginLeft')::numeric,
           columns = (v_n ->> 'columns')::numeric, rows = (v_n ->> 'rows')::numeric,
           label_width = (v_n ->> 'labelWidth')::numeric, label_height = (v_n ->> 'labelHeight')::numeric,
           gap_x = (v_n ->> 'gapX')::numeric, gap_y = (v_n ->> 'gapY')::numeric, elements = v_elements,
           is_active = COALESCE((p_data ->> 'isActive')::boolean, t.is_active)
     WHERE t.id = p_id
    RETURNING t.id INTO v_id;
  END IF;
  RETURN v_id;
END;
$$;

-- Guarda uma imagem para as etiquetas. A mesma imagem enviada de novo devolve a que já existe.
CREATE FUNCTION app.save_label_image(p_name text, p_mime text, p_content bytea) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_name text := pg_catalog.left(COALESCE(NULLIF(pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_name, ''), '\s+', ' ', 'g')), ''), 'Imagem'), 80);
  v_digest text;
  v_id uuid;
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('labels.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Imagem de etiqueta sem labels.manage.';
  END IF;
  IF p_mime IS NULL OR p_content IS NULL OR p_mime NOT IN ('image/jpeg', 'image/png', 'image/webp')
     OR pg_catalog.octet_length(p_content) NOT BETWEEN 64 AND 1048576 THEN
    RAISE EXCEPTION 'A imagem da etiqueta é inválida.' USING ERRCODE = 'FA351', DETAIL = 'Tipo ou tamanho da imagem.';
  END IF;
  v_digest := pg_catalog.encode(pg_catalog.sha256(p_content), 'hex');
  SELECT i.id INTO v_id FROM public.label_image i
   WHERE i.economic_group_id = v_group AND i.sha256 = v_digest AND i.deleted_at IS NULL;
  IF v_id IS NULL THEN
    INSERT INTO public.label_image (economic_group_id, name, mime, sha256, content)
    VALUES (v_group, pg_catalog.btrim(v_name), p_mime, v_digest, p_content)
    RETURNING id INTO v_id;
  END IF;
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'sha256', v_digest, 'name', (SELECT i.name FROM public.label_image i WHERE i.id = v_id));
END;
$$;

-- Conteúdo de uma imagem do grupo, para a tela e a impressão.
CREATE FUNCTION app.label_image_content(p_id uuid) RETURNS TABLE (mime text, sha256 text, content bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('labels.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Imagem de etiqueta sem products.view.';
  END IF;
  RETURN QUERY
    SELECT i.mime, i.sha256, i.content FROM public.label_image i
     WHERE i.id = p_id AND i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON label_image, v_label_image, label_template, v_label_template TO farmaerp_app;
GRANT EXECUTE ON FUNCTION
  app.label_templates(), app.save_label_template(uuid, jsonb), app.save_label_image(text, text, bytea),
  app.label_image_content(uuid)
  TO farmaerp_app;
