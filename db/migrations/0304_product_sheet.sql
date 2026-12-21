-- Up Migration

-- Manutenção de produtos em planilha (Produtos e estoque > Manutenção de produtos).
--   * Leitura: a lista inteira do grupo, por páginas, com a mesma busca da lista de produtos. Roda com
--     as permissões de quem pergunta (RLS): o estoque é o das filiais que a pessoa vê.
--   * Gravação: até 500 produtos, tudo ou nada, só os campos alterados. Cada campo passa pela regra que
--     já existe (cadastro, dados fiscais, preço da rede, status da rede) e pede a mesma permissão.

-- Linhas da planilha dos produtos informados, na ordem informada.
CREATE FUNCTION app.product_sheet_rows(p_ids uuid[]) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', p.id, 'version', p.version, 'code', p.code, 'name', p.display_name,
           -- Vinculado ao Catálogo: o fabricante é o de lá.
           'manufacturer', COALESCE(m.name, p.own_manufacturer), 'linked', p.catalog_product_id IS NOT NULL,
           'category_id', p.category_id, 'price_family_id', p.price_family_id,
           'pricing_group_id', p.pricing_group_id, 'commission_group_id', p.commission_group_id,
           'kind', p.kind, 'kind_locked', app.product_kind_locked(p.id), 'unit', p.unit,
           'fraction_quantity', p.fraction_quantity, 'uses_pmc', p.uses_pmc,
           'online_sale_blocked', p.online_sale_blocked,
           'own_ncm', p.own_ncm, 'own_cest', p.own_cest, 'tax_origin', p.tax_origin,
           -- O que o Catálogo informa e vale no lugar do próprio (a origem é o contrário).
           'catalog_ncm', cp.ncm, 'catalog_cest', cp.cest, 'catalog_tax_origin', cp.tax_origin,
           'barcode', codes.main, 'barcode_count', codes.total,
           'price', (
             SELECT pp.price FROM public.product_price pp
              WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
              ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
           ),
           'status', (
             SELECT n.status FROM public.product_network_status n
              WHERE n.product_id = p.id AND n.deleted_at IS NULL
           ),
           -- Vazio para quem não vê estoque.
           'stock', CASE WHEN stock_access.allowed THEN COALESCE((
             SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
              WHERE sb.product_id = p.id AND sb.deleted_at IS NULL
           ), 0) END
         ) ORDER BY asked.position), '[]'::jsonb)
    FROM pg_catalog.unnest(p_ids) WITH ORDINALITY AS asked(id, position)
   CROSS JOIN (SELECT app.has_permission_anywhere('stock.view') AS allowed) AS stock_access
    JOIN public.product p ON p.id = asked.id AND p.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN LATERAL (
      SELECT pg_catalog.max(b.code) FILTER (WHERE b.is_primary) AS main, pg_catalog.count(*) AS total
        FROM public.product_barcode b
       WHERE b.product_id = p.id AND b.deleted_at IS NULL
    ) AS codes ON true
$$;

-- Uma página da planilha: {total, offset, items}. Primeiro acha e ordena os produtos; o que custa caro
-- (estoque, preço, trava do tipo) só é calculado para os da página.
-- Filtros (o que não vier não filtra; vazio [null] acha o que está sem preencher):
--   q, manufacturer (nome, sem acento nem caixa), department (id), kind, status (o da rede).
CREATE FUNCTION app.product_sheet(p_filters jsonb, p_sort text, p_desc boolean, p_offset integer, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_raw CONSTANT text := pg_catalog.btrim(COALESCE(p_filters ->> 'q', ''));
  v_patterns CONSTANT text[] := app.search_patterns(p_filters ->> 'q');
  v_by_manufacturer CONSTANT boolean := COALESCE(p_filters ? 'manufacturer', false);
  v_manufacturer CONSTANT text := app.normalize_search(pg_catalog.btrim(COALESCE(p_filters ->> 'manufacturer', '')));
  v_by_department CONSTANT boolean := COALESCE(p_filters ? 'department', false);
  v_department CONSTANT uuid := (p_filters ->> 'department')::uuid;
  v_kind CONSTANT text := p_filters ->> 'kind';
  v_status CONSTANT text := p_filters ->> 'status';
  v_desc CONSTANT boolean := COALESCE(p_desc, false);
  v_offset CONSTANT integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_limit CONSTANT integer := LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500);
  v_by_barcode uuid;
  v_ids uuid[];
  v_total bigint;
BEGIN
  IF v_raw <> '' THEN
    SELECT b.product_id INTO v_by_barcode FROM public.product_barcode b
     WHERE b.code = app.normalize_barcode(v_raw) AND b.deleted_at IS NULL;
  END IF;

  WITH found AS MATERIALIZED (
    SELECT p.id, p.display_name,
           CASE p_sort
             WHEN 'manufacturer' THEN COALESCE(m.name, p.own_manufacturer)
             WHEN 'category' THEN pg_catalog.concat_ws(' ', top.name, up.name, c.name)
             WHEN 'status' THEN n.status
           END AS text_key,
           CASE p_sort
             WHEN 'code' THEN p.code::numeric
             WHEN 'price' THEN (
               SELECT pp.price FROM public.product_price pp
                WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
                ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
             )
           END AS number_key
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
      LEFT JOIN public.product_network_status n ON n.product_id = p.id AND n.deleted_at IS NULL
      -- A categoria do produto pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN public.product_category c ON c.id = p.category_id
      LEFT JOIN public.product_category up ON up.id = c.parent_id
      LEFT JOIN public.product_category top ON top.id = up.parent_id
     WHERE p.deleted_at IS NULL
       AND (NOT v_by_manufacturer
            OR app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) = v_manufacturer)
       AND (NOT v_by_department
            OR (v_department IS NULL AND p.category_id IS NULL)
            OR v_department IN (c.id, up.id, top.id))
       AND (v_kind IS NULL OR p.kind = v_kind)
       AND (v_status IS NULL OR n.status = v_status)
       -- A mesma busca da lista de produtos.
       AND (v_raw = ''
            OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (v_patterns)
            OR p.code::text = v_raw
            OR p.id = v_by_barcode)
  ), page AS (
    SELECT f.id, pg_catalog.row_number() OVER () AS position
      FROM (
        SELECT found.id FROM found
         ORDER BY CASE WHEN NOT v_desc THEN found.text_key END,
                  CASE WHEN v_desc THEN found.text_key END DESC NULLS LAST,
                  CASE WHEN NOT v_desc THEN found.number_key END,
                  CASE WHEN v_desc THEN found.number_key END DESC NULLS LAST,
                  -- Só na ordem pelo nome o sentido vale para ele; nas outras, o nome desempata.
                  CASE WHEN v_desc AND COALESCE(p_sort, 'name') = 'name' THEN found.display_name END DESC NULLS LAST,
                  found.display_name, found.id
         OFFSET v_offset LIMIT v_limit
      ) f
  )
  SELECT (SELECT pg_catalog.count(*) FROM found),
         (SELECT pg_catalog.array_agg(page.id ORDER BY page.position) FROM page)
    INTO v_total, v_ids;

  RETURN pg_catalog.jsonb_build_object(
    'total', v_total, 'offset', v_offset, 'items', app.product_sheet_rows(COALESCE(v_ids, '{}'))
  );
END;
$$;

-- O que a pessoa pode alterar (as mesmas conferências da gravação: a permissão precisa valer na rede)
-- e os fabricantes que já existem, para o filtro e a sugestão ao digitar.
CREATE FUNCTION app.product_sheet_options() RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'can', pg_catalog.jsonb_build_object(
      'manage', app.has_permission('products.manage'), 'price', app.has_permission('products.price'),
      'status', app.has_permission('products.status'), 'stock', app.has_permission_anywhere('stock.view')
    ),
    'manufacturers', COALESCE((
      SELECT pg_catalog.jsonb_agg(names.name ORDER BY names.name)
        FROM (
          SELECT DISTINCT COALESCE(m.name, p.own_manufacturer) AS name
            FROM public.product p
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
           WHERE p.deleted_at IS NULL
        ) AS names
       WHERE names.name IS NOT NULL
    ), '[]'::jsonb)
  )
$$;

-- Dados do cadastro: só muda o que veio no pedido. Diferente de app.update_product, que regrava o
-- cadastro inteiro (o que falta vira vazio), e sem tocar no vínculo com o Catálogo. As regras de cada
-- campo são as das triggers e restrições da tabela, que valem para qualquer caminho.
CREATE FUNCTION app.update_product_fields(p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  target public.product := app.lock_product(p_product_id);
  v_fraction numeric := (p_data ->> 'fractionQuantity')::numeric;
BEGIN
  IF p_data ? 'ownManufacturer' AND target.catalog_product_id IS NOT NULL THEN
    RAISE EXCEPTION 'O fabricante deste produto vem do Catálogo.'
      USING ERRCODE = 'FA392', DETAIL = pg_catalog.format('product %s.', target.id);
  END IF;
  -- Mais casas do que a coluna guarda seria arredondado em silêncio.
  IF pg_catalog.length(p_data ->> 'displayName') > 200 OR pg_catalog.length(p_data ->> 'ownManufacturer') > 200
     OR v_fraction <> pg_catalog.round(v_fraction, 3) OR v_fraction > 9999999 THEN
    RAISE EXCEPTION 'Os dados do produto são inválidos.'
      USING ERRCODE = 'FA609', DETAIL = 'Texto longo demais ou fracionamento fora do limite.';
  END IF;
  UPDATE public.product p
     SET display_name = CASE WHEN p_data ? 'displayName'
                             THEN pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')) ELSE p.display_name END,
         own_manufacturer = CASE WHEN p_data ? 'ownManufacturer'
                                 THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') ELSE p.own_manufacturer END,
         category_id = CASE WHEN p_data ? 'categoryId' THEN (p_data ->> 'categoryId')::uuid ELSE p.category_id END,
         price_family_id = CASE WHEN p_data ? 'priceFamilyId' THEN (p_data ->> 'priceFamilyId')::uuid ELSE p.price_family_id END,
         pricing_group_id = CASE WHEN p_data ? 'pricingGroupId' THEN (p_data ->> 'pricingGroupId')::uuid ELSE p.pricing_group_id END,
         commission_group_id = CASE WHEN p_data ? 'commissionGroupId'
                                    THEN (p_data ->> 'commissionGroupId')::uuid ELSE p.commission_group_id END,
         kind = CASE WHEN p_data ? 'kind' THEN COALESCE(p_data ->> 'kind', '') ELSE p.kind END,
         unit = CASE WHEN p_data ? 'unit'
                     THEN pg_catalog.upper(pg_catalog.btrim(COALESCE(p_data ->> 'unit', ''))) ELSE p.unit END,
         fraction_quantity = CASE WHEN p_data ? 'fractionQuantity' THEN v_fraction ELSE p.fraction_quantity END,
         online_sale_blocked = CASE WHEN p_data ? 'onlineSaleBlocked'
                                    THEN (p_data ->> 'onlineSaleBlocked')::boolean ELSE p.online_sale_blocked END
   WHERE p.id = target.id AND p.economic_group_id = group_id;
END;
$$;

-- Dados fiscais do cadastro: agora também o CEST próprio (vale quando o Catálogo não informa o dele).
CREATE OR REPLACE FUNCTION app.set_product_tax_info(p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  v_origin text := NULLIF(pg_catalog.btrim(COALESCE(p_data ->> 'taxOrigin', '')), '');
  v_ncm text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'ownNcm', ''), '[. ]', '', 'g'), '');
  v_cest text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'ownCest', ''), '[. ]', '', 'g'), '');
  v_nbs text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'ownNbs', ''), '[. ]', '', 'g'), '');
BEGIN
  IF v_origin !~ '^[0-8]$' THEN
    RAISE EXCEPTION 'A origem ou a NBS do produto é inválida.' USING ERRCODE = 'FA294', DETAIL = 'Origem.';
  END IF;
  -- A restrição da tabela fala da importação das notas; aqui o aviso é do cadastro.
  IF v_ncm !~ '^[0-9]{8}$' THEN
    RAISE EXCEPTION 'O NCM do produto é inválido.' USING ERRCODE = 'FA295', DETAIL = 'NCM.';
  END IF;
  IF v_cest !~ '^[0-9]{7}$' THEN
    RAISE EXCEPTION 'O CEST do produto é inválido.' USING ERRCODE = 'FA393', DETAIL = 'CEST.';
  END IF;
  UPDATE public.product p
     SET tax_origin = CASE WHEN p_data ? 'taxOrigin' THEN v_origin::smallint ELSE p.tax_origin END,
         own_ncm = CASE WHEN p_data ? 'ownNcm' THEN v_ncm ELSE p.own_ncm END,
         own_cest = CASE WHEN p_data ? 'ownCest' THEN v_cest ELSE p.own_cest END,
         own_nbs = CASE WHEN p_data ? 'ownNbs' THEN v_nbs ELSE p.own_nbs END
   WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
END;
$$;

-- Uma parte da linha da planilha (cadastro, respeita PMC, fiscal, preço ou status). Devolve vazio
-- quando gravou ou {code, constraint} com o erro da regra, já desfeito. Falha que não é dos dados
-- (conexão, trava, defeito) não vira erro da linha: sobe e derruba a gravação inteira.
CREATE FUNCTION app.try_product_sheet_step(p_product_id uuid, p_step text, p_data jsonb, p_reason text) RETURNS jsonb
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_state text;
  v_constraint text;
BEGIN
  CASE p_step
    WHEN 'fields' THEN PERFORM app.update_product_fields(p_product_id, p_data);
    WHEN 'pmc' THEN PERFORM app.set_product_uses_pmc(p_product_id, (p_data ->> 'usesPmc')::boolean);
    WHEN 'tax' THEN PERFORM app.set_product_tax_info(p_product_id, p_data);
    WHEN 'price' THEN
      IF (p_data ->> 'price')::numeric <> pg_catalog.round((p_data ->> 'price')::numeric, 2) THEN
        RAISE EXCEPTION 'O preço informado é inválido.' USING ERRCODE = 'FA613', DETAIL = 'Mais de duas casas.';
      END IF;
      PERFORM app.set_product_price(p_product_id, NULL, (p_data ->> 'price')::numeric, p_reason);
      -- A margem acompanha o preço novo (rede e filiais que usam o preço da rede).
      PERFORM app.refresh_product_margins(p_product_id, COALESCE(NULLIF(pg_catalog.btrim(p_reason), ''),
        'Margem pelo preço da manutenção de produtos'));
    WHEN 'status' THEN PERFORM app.set_product_status(p_product_id, true, NULL::uuid[], p_data ->> 'status', p_reason);
  END CASE;
  RETURN NULL;
EXCEPTION WHEN OTHERS THEN
  GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_constraint = CONSTRAINT_NAME;
  IF v_state !~ '^(FA|22|23)' THEN
    RAISE;
  END IF;
  RETURN pg_catalog.jsonb_build_object('code', v_state, 'constraint', NULLIF(v_constraint, ''));
END;
$$;

-- Grava as alterações da planilha: ou tudo, ou nada. Cada item é {id, version, changes, was}: a versão
-- do produto que a tela mostrava, só os campos alterados e, para preço e status da rede (que ficam em
-- outras tabelas), o valor que a tela mostrava. Devolve {saved, errors}; com erro, nada fica gravado e
-- errors traz todos os achados: {product_id, field, code, constraint} (sem campo: vale para a linha).
CREATE FUNCTION app.save_product_sheet(p_items jsonb, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_max CONSTANT integer := 500;
  -- Na ordem de gravar: o preço é conferido contra o PMC, então vem depois do "respeita PMC".
  v_steps CONSTANT jsonb := '[
    {"step": "fields", "keys": ["displayName", "ownManufacturer", "categoryId", "priceFamilyId", "pricingGroupId",
                                "commissionGroupId", "kind", "unit", "fractionQuantity", "onlineSaleBlocked"]},
    {"step": "pmc", "keys": ["usesPmc"]},
    {"step": "tax", "keys": ["ownNcm", "ownCest", "taxOrigin"]},
    {"step": "price", "keys": ["price"]},
    {"step": "status", "keys": ["status"]}
  ]';
  v_group uuid := app.current_user_group();
  v_count integer;
  v_ids uuid[];
  v_item record;
  v_step record;
  v_product public.product;
  v_part jsonb;
  v_error jsonb;
  v_key text;
  v_found boolean;
  v_current text;
  v_shown text;
  v_errors jsonb := '[]'::jsonb;
BEGIN
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Planilha de produtos sem usuário.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR p_items = '[]'::jsonb THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Planilha de produtos sem itens.';
  END IF;
  v_count := pg_catalog.jsonb_array_length(p_items);
  IF v_count > v_max THEN
    RAISE EXCEPTION 'A planilha tem produtos demais para salvar de uma vez.'
      USING ERRCODE = 'FA391', DETAIL = pg_catalog.format('%s de %s produtos.', v_count, v_max);
  END IF;
  SELECT pg_catalog.array_agg(DISTINCT (item ->> 'id')::uuid) INTO v_ids
    FROM pg_catalog.jsonb_array_elements(p_items) AS item;
  IF pg_catalog.array_length(v_ids, 1) IS DISTINCT FROM v_count
     OR pg_catalog.array_position(v_ids, NULL) IS NOT NULL
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_items) AS item
        WHERE pg_catalog.jsonb_typeof(item -> 'changes') IS DISTINCT FROM 'object'
           OR item -> 'changes' = '{}'::jsonb
           OR (item ->> 'version') IS NULL
           -- Preço e status precisam do valor que a tela mostrava (pode ser vazio, mas tem de vir).
           OR (item -> 'changes' ? 'price' AND NOT COALESCE(item -> 'was' ? 'price', false))
           OR (item -> 'changes' ? 'status' AND NOT COALESCE(item -> 'was' ? 'status', false))
           OR EXISTS (
             SELECT 1 FROM pg_catalog.jsonb_object_keys(item -> 'changes') AS sent(key)
              WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.jsonb_array_elements(v_steps) AS step WHERE step -> 'keys' ? sent.key
              )
           )
     ) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Planilha de produtos com item repetido, sem versão ou com campo desconhecido.';
  END IF;
  -- O status exige o motivo; é um só para a planilha toda, então o aviso também.
  IF pg_catalog.btrim(COALESCE(p_reason, '')) = '' AND EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_items) AS item WHERE item -> 'changes' ? 'status'
  ) THEN
    RAISE EXCEPTION 'Informe o motivo desta ação.'
      USING ERRCODE = 'FA302', DETAIL = 'Status da rede na planilha sem motivo.';
  END IF;

  -- Tudo o que este bloco grava se desfaz junto quando a lista de erros não termina vazia.
  BEGIN
    -- A ordem fixa das travas evita bloqueio mútuo entre duas planilhas.
    PERFORM 1 FROM public.product p
      WHERE p.id = ANY (v_ids) AND p.economic_group_id = v_group AND p.deleted_at IS NULL
      ORDER BY p.id
      FOR UPDATE;
    -- Conferido só no fim da transação, o erro não diria de qual produto é.
    SET CONSTRAINTS public.assert_primary_barcode IMMEDIATE;

    FOR v_item IN
      SELECT (item ->> 'id')::uuid AS id, item -> 'version' AS version, item -> 'changes' AS changes, item -> 'was' AS was
        FROM pg_catalog.jsonb_array_elements(p_items) AS item
       ORDER BY 1
    LOOP
      SELECT * INTO v_product FROM public.product p
       WHERE p.id = v_item.id AND p.economic_group_id = v_group AND p.deleted_at IS NULL;
      IF NOT FOUND THEN
        v_errors := v_errors || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL, 'code', 'FA006');
        CONTINUE;
      END IF;
      -- Cada gravação abaixo aumenta a versão: a conferência é uma só, antes delas.
      IF v_product.version::text <> (v_item.version #>> '{}') THEN
        v_errors := v_errors || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL, 'code', 'FA390');
      END IF;

      FOR v_step IN
        SELECT step.value ->> 'step' AS name, step.value -> 'keys' AS keys
          FROM pg_catalog.jsonb_array_elements(v_steps) WITH ORDINALITY AS step(value, position)
         ORDER BY step.position
      LOOP
        SELECT pg_catalog.jsonb_object_agg(change.key, change.value) INTO v_part
          FROM pg_catalog.jsonb_each(v_item.changes) AS change
         WHERE v_step.keys ? change.key;
        CONTINUE WHEN v_part IS NULL;

        IF v_step.name IN ('price', 'status') THEN
          IF v_step.name = 'price' THEN
            v_current := app.network_price(v_item.id)::text;
            v_shown := (v_item.was ->> 'price')::numeric(12, 2)::text;
          ELSE
            v_shown := v_item.was ->> 'status';
            SELECT n.status INTO v_current FROM public.product_network_status n
             WHERE n.product_id = v_item.id AND n.deleted_at IS NULL;
          END IF;
          IF v_current IS DISTINCT FROM v_shown THEN
            v_errors := v_errors || pg_catalog.jsonb_build_object(
              'product_id', v_item.id, 'field', v_step.name, 'code', 'FA390');
            CONTINUE;
          END IF;
          -- Preço igual ao da rede não vira outra linha no histórico.
          CONTINUE WHEN v_step.name = 'price' AND app.network_price(v_item.id) = (v_part ->> 'price')::numeric;
        END IF;

        v_error := app.try_product_sheet_step(v_item.id, v_step.name, v_part, p_reason);
        CONTINUE WHEN v_error IS NULL;

        -- A regra para no primeiro erro: campo a campo, a resposta traz todos, cada um no seu lugar.
        v_found := false;
        FOR v_key IN SELECT pg_catalog.jsonb_object_keys(v_part) LOOP
          v_error := COALESCE(app.try_product_sheet_step(
            v_item.id, v_step.name, pg_catalog.jsonb_build_object(v_key, v_part -> v_key), p_reason
          ), 'null'::jsonb);
          CONTINUE WHEN v_error = 'null'::jsonb;
          v_found := true;
          v_errors := v_errors || (v_error || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', v_key));
        END LOOP;
        IF NOT v_found THEN
          -- Só a combinação dos campos falha: o erro é da linha.
          v_error := app.try_product_sheet_step(v_item.id, v_step.name, v_part, p_reason);
          v_errors := v_errors || (COALESCE(v_error, '{"code": "FA609"}'::jsonb)
            || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL));
        END IF;
      END LOOP;
    END LOOP;

    IF v_errors <> '[]'::jsonb THEN
      RAISE SQLSTATE 'SH001' USING MESSAGE = 'Planilha de produtos com erros.';
    END IF;
    SET CONSTRAINTS public.assert_primary_barcode DEFERRED;
  EXCEPTION WHEN SQLSTATE 'SH001' THEN
    RETURN pg_catalog.jsonb_build_object('saved', 0, 'errors', v_errors);
  END;
  RETURN pg_catalog.jsonb_build_object('saved', v_count, 'errors', v_errors);
END;
$$;

REVOKE ALL ON FUNCTION
  app.product_sheet_rows(uuid[]),
  app.product_sheet(jsonb, text, boolean, integer, integer),
  app.product_sheet_options(),
  app.update_product_fields(uuid, jsonb),
  app.set_product_tax_info(uuid, jsonb),
  app.try_product_sheet_step(uuid, text, jsonb, text),
  app.save_product_sheet(jsonb, text)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.product_sheet_rows(uuid[]),
  app.product_sheet(jsonb, text, boolean, integer, integer),
  app.product_sheet_options(),
  app.set_product_tax_info(uuid, jsonb),
  app.save_product_sheet(jsonb, text)
TO farmaerp_app;
