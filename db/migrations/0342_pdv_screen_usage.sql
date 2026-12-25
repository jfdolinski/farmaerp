-- Up Migration

-- Uso do sistema, segunda entrega: PDV e tela do cliente.
--
-- O terminal junta as aberturas no banco local e manda um resumo de tempos em tempos pela outbox
-- (kind screen_usage), com ou sem internet na hora do uso. O recibo da sincronização garante que o
-- mesmo resumo não soma duas vezes.
-- Linha fora do formato é ignorada, e não vira conflito: a contagem nunca pode aparecer como problema
-- na Sincronização nem segurar as vendas.

CREATE FUNCTION app.sync_apply_screen_usage(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item jsonb;
  opened integer;
  last_at timestamptz;
  person uuid;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload -> 'items') IS DISTINCT FROM 'array' THEN RETURN; END IF;
  FOR item IN SELECT i.value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') WITH ORDINALITY i (value, n) WHERE i.n <= 300 LOOP
    CONTINUE WHEN pg_catalog.jsonb_typeof(item) <> 'object'
      OR COALESCE(item ->> 'app', '') NOT IN ('pdv', 'display')
      OR COALESCE(item ->> 'screen', '') !~ '^[a-z]+(-[a-z]+)*$' OR pg_catalog.length(item ->> 'screen') > 100
      OR COALESCE(item ->> 'count', '') !~ '^[1-9][0-9]{0,4}$'
      OR COALESCE(item ->> 'last', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
      OR COALESCE(item ->> 'user_id', '') !~ '^([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})?$';
    BEGIN
      last_at := (item ->> 'last')::timestamptz;
    EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
      CONTINUE;
    END;
    -- Relógio do aparelho muito fora: contaria num dia que não existiu.
    CONTINUE WHEN last_at < pg_catalog.now() - interval '60 days' OR last_at > pg_catalog.now() + interval '1 day';
    opened := (item ->> 'count')::integer;
    -- Pessoa de outro cliente (terminal trocado) fica sem pessoa.
    SELECT u.id INTO person FROM public.user_account u
     WHERE u.id = NULLIF(item ->> 'user_id', '')::uuid AND u.economic_group_id = p_group_id;
    INSERT INTO public.screen_usage AS s (economic_group_id, branch_id, terminal_id, usage_day, app, screen, user_id, opened_count, last_opened_at)
    VALUES (p_group_id, p_terminal.branch_id, p_terminal.id, (last_at AT TIME ZONE 'America/Sao_Paulo')::date,
            item ->> 'app', item ->> 'screen', person, opened, last_at)
    ON CONFLICT (economic_group_id, usage_day, app, user_id, terminal_id, branch_id, screen, tab) WHERE deleted_at IS NULL
    DO UPDATE SET opened_count = LEAST(s.opened_count::bigint + excluded.opened_count, 2000000000)::integer,
                  last_opened_at = GREATEST(s.last_opened_at, excluded.last_opened_at);
  END LOOP;
END;
$$;

-- Igual à 0331, com o uso das telas.
CREATE OR REPLACE FUNCTION app.pdv_apply_item(
  p_terminal public.terminal, p_group_id uuid, p_kind text, p_item_id uuid, p_payload jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  CASE p_kind
    WHEN 'log' THEN
      PERFORM app.sync_apply_log(p_terminal, p_group_id, p_item_id, p_payload);
    WHEN 'cash_session_open' THEN
      PERFORM app.sync_apply_cash_open(p_terminal, p_group_id, p_payload);
    WHEN 'sale' THEN
      PERFORM app.sync_apply_sale(p_terminal, p_group_id, p_payload);
      PERFORM app.sync_apply_sale_discount_mode(p_payload);
    WHEN 'sale_return' THEN
      PERFORM app.sync_apply_return(p_terminal, p_group_id, p_payload);
    WHEN 'quote' THEN
      PERFORM app.sync_apply_quote(p_terminal, p_group_id, p_payload);
    WHEN 'cash_movement' THEN
      PERFORM app.sync_apply_cash_movement(p_terminal, p_group_id, p_payload);
    WHEN 'cash_session_close' THEN
      PERFORM app.sync_apply_cash_close(p_terminal, p_group_id, p_payload);
    WHEN 'auth_event' THEN
      PERFORM app.sync_apply_auth_event(p_terminal, p_group_id, p_payload);
    WHEN 'face_enrollment' THEN
      PERFORM app.sync_apply_face_enrollment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_payment' THEN
      PERFORM app.sync_apply_credit_payment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_receipt' THEN
      PERFORM app.sync_apply_credit_receipt(p_terminal, p_group_id, p_payload);
    WHEN 'health_professional' THEN
      PERFORM app.sync_apply_pdv_prescriber(p_terminal, p_group_id, p_payload);
    WHEN 'nfce' THEN
      PERFORM app.sync_apply_nfce(p_terminal, p_group_id, p_payload);
    WHEN 'cart_discard' THEN
      PERFORM app.sync_apply_cart_discard(p_terminal, p_group_id, p_payload);
    WHEN 'sale_delivery' THEN
      PERFORM app.sync_apply_sale_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    WHEN 'sale_checkout' THEN
      PERFORM app.sync_apply_sale_checkout(p_terminal, p_group_id, p_payload);
    WHEN 'sale_invoice_document' THEN
      PERFORM app.sync_apply_sale_invoice_document(p_terminal, p_group_id, p_payload);
    WHEN 'table_layout' THEN
      PERFORM app.sync_apply_table_layout(p_terminal, p_group_id, p_payload);
    WHEN 'purchase_request' THEN
      PERFORM app.sync_apply_purchase_request(p_terminal, p_group_id, p_payload);
    WHEN 'sale_print' THEN
      PERFORM app.sync_apply_sale_print(p_terminal, p_group_id, p_payload);
    WHEN 'screen_usage' THEN
      PERFORM app.sync_apply_screen_usage(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- Igual à 0341, com o uso por filial do cliente escolhido.
CREATE OR REPLACE FUNCTION app.screen_usage_board(p_from date, p_to date, p_group uuid DEFAULT NULL, p_app text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  previous_from date;
BEGIN
  PERFORM app.require_platform_admin();
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366
     OR (p_app IS NOT NULL AND p_app NOT IN ('web', 'pdv', 'staff', 'display', 'print')) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros do uso do sistema.';
  END IF;
  previous_from := p_from - (p_to - p_from + 1);
  RETURN (
    WITH used AS MATERIALIZED (
      SELECT u.economic_group_id, u.branch_id, u.usage_day, u.app, u.screen, u.tab, u.user_id, u.opened_count, u.last_opened_at
        FROM public.screen_usage u
       WHERE u.usage_day BETWEEN p_from AND p_to AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
    ), by_app AS (
      SELECT x.economic_group_id, pg_catalog.jsonb_object_agg(x.app, x.opened) AS apps
        FROM (SELECT u.economic_group_id, u.app, pg_catalog.sum(u.opened_count) AS opened
                FROM used u WHERE u.tab = '' GROUP BY 1, 2) x
       GROUP BY 1
    ), totals AS (
      SELECT u.economic_group_id, pg_catalog.count(DISTINCT u.usage_day) AS days, pg_catalog.count(DISTINCT u.user_id) AS people,
             pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = '') AS opened
        FROM used u GROUP BY 1
    ), previous AS (
      SELECT u.economic_group_id, pg_catalog.sum(u.opened_count) AS opened
        FROM public.screen_usage u
       WHERE u.usage_day BETWEEN previous_from AND p_from - 1 AND u.tab = '' AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
       GROUP BY 1
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', p_from,
      'to', p_to,
      'previous_from', previous_from,
      'previous_to', p_from - 1,
      -- Primeiro dia com contagem: antes dele não há com o que comparar.
      'since', (SELECT pg_catalog.min(u.usage_day) FROM public.screen_usage u),
      'clients', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'group_id', g.id,
                 'name', g.name,
                 -- A última vez não depende do período: mostra há quanto tempo o cliente não usa.
                 'last_used_at', (SELECT pg_catalog.max(u.last_opened_at) FROM public.screen_usage u
                                   WHERE u.economic_group_id = g.id AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
                                     AND u.usage_day = (SELECT pg_catalog.max(d.usage_day) FROM public.screen_usage d
                                                         WHERE d.economic_group_id = g.id AND d.deleted_at IS NULL AND (p_app IS NULL OR d.app = p_app))),
                 'days', COALESCE(t.days, 0),
                 'people', COALESCE(t.people, 0),
                 'opened', COALESCE(t.opened, 0),
                 'previous_opened', COALESCE(p.opened, 0),
                 'apps', COALESCE(b.apps, '{}'::jsonb)) ORDER BY COALESCE(t.opened, 0) DESC, g.name, g.id)
          FROM public.economic_group g
          LEFT JOIN totals t ON t.economic_group_id = g.id
          LEFT JOIN previous p ON p.economic_group_id = g.id
          LEFT JOIN by_app b ON b.economic_group_id = g.id
         WHERE g.deleted_at IS NULL), '[]'::jsonb),
      'screens', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'app', s.app, 'screen', s.screen, 'tab', s.tab, 'opened', s.opened, 'clients', s.clients,
                 'people', s.people, 'last_opened_at', s.last_opened_at) ORDER BY s.opened DESC, s.app, s.screen, s.tab)
          FROM (SELECT u.app, u.screen, u.tab, pg_catalog.sum(u.opened_count) AS opened,
                       pg_catalog.count(DISTINCT u.economic_group_id) AS clients, pg_catalog.count(DISTINCT u.user_id) AS people,
                       pg_catalog.max(u.last_opened_at) AS last_opened_at
                  FROM used u WHERE p_group IS NULL OR u.economic_group_id = p_group
                 GROUP BY 1, 2, 3) s), '[]'::jsonb),
      'days', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('day', d.usage_day, 'opened', d.opened, 'people', d.people) ORDER BY d.usage_day)
          FROM (SELECT u.usage_day, COALESCE(pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = ''), 0) AS opened,
                       pg_catalog.count(DISTINCT u.user_id) AS people
                  FROM used u WHERE p_group IS NULL OR u.economic_group_id = p_group
                 GROUP BY 1) d), '[]'::jsonb),
      -- Só com o cliente escolhido. A retaguarda não tem filial e fica fora.
      'branches', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', x.branch_id, 'name', br.name, 'app', x.app, 'opened', x.opened, 'people', x.people,
                 'days', x.days, 'last_opened_at', x.last_opened_at) ORDER BY br.name, x.app)
          FROM (SELECT u.branch_id, u.app, pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = '') AS opened,
                       pg_catalog.count(DISTINCT u.user_id) AS people, pg_catalog.count(DISTINCT u.usage_day) AS days,
                       pg_catalog.max(u.last_opened_at) AS last_opened_at
                  FROM used u WHERE u.economic_group_id = p_group AND u.branch_id IS NOT NULL
                 GROUP BY 1, 2) x
          JOIN public.branch br ON br.id = x.branch_id), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
