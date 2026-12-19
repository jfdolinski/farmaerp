-- Up Migration

-- WhatsApp, entrega 2 (parte A): mensagens automáticas ao cliente, pela fila da entrega 1.
--   sale_invoice: a nota da venda foi autorizada (resumo e o endereço de consulta da nota);
--   credit_due: o crediário vence em alguns dias;
--   credit_overdue: o crediário venceu e continua em aberto.
-- Só recebe o cliente que deu o consentimento LGPD novo "whatsapp" e tem telefone no cadastro. Cada
-- filial liga cada tipo (todos nascem desligados), ajusta o texto e os dias dos avisos. A mesma
-- nota ou o mesmo vencimento nunca gera duas mensagens. Na hora de enviar, tudo é conferido de
-- novo: consentimento retirado, nota cancelada, parcela paga ou mensagem velha não saem.

ALTER TABLE customer_consent_event DROP CONSTRAINT customer_consent_event_purpose_check;
ALTER TABLE customer_consent_event ADD CONSTRAINT customer_consent_event_purpose_check CHECK (purpose IN (
  'marketing', 'facial_recognition', 'cashback', 'purchase_email', 'whatsapp'
));

CREATE OR REPLACE FUNCTION app.customer_consents(p_customer_id uuid)
RETURNS TABLE (purpose text, granted boolean, channel text, decided_at timestamptz, author text)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT purposes.purpose, latest.granted, latest.channel, latest.created_at, latest.author
    FROM (VALUES ('marketing'), ('facial_recognition'), ('cashback'), ('purchase_email'), ('whatsapp')) AS purposes(purpose)
    LEFT JOIN LATERAL (
      SELECT e.granted, e.channel, e.created_at, u.name AS author
        FROM public.customer_consent_event e
        LEFT JOIN public.user_account u ON u.id = e.updated_by
       WHERE e.customer_id = p_customer_id AND e.purpose = purposes.purpose AND e.deleted_at IS NULL
       ORDER BY e.created_at DESC, e.id DESC LIMIT 1
    ) AS latest ON true
   -- Sem acesso ao cliente, nada aparece.
   WHERE EXISTS (SELECT 1 FROM public.customer c WHERE c.id = p_customer_id)
$$;

-- A decisão mais recente do cliente sobre receber mensagens pelo WhatsApp.
CREATE FUNCTION app.whatsapp_consent(p_customer_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE((
    SELECT e.granted FROM public.customer_consent_event e
     WHERE e.customer_id = p_customer_id AND e.purpose = 'whatsapp' AND e.deleted_at IS NULL
     ORDER BY e.created_at DESC, e.id DESC LIMIT 1
  ), false)
$$;
REVOKE ALL ON FUNCTION app.whatsapp_consent(uuid) FROM PUBLIC;

-- ===== O que cada filial envia sozinha =====

CREATE TABLE branch_whatsapp_notice (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  kind text NOT NULL CONSTRAINT branch_whatsapp_notice_kind_check CHECK (kind IN ('sale_invoice', 'credit_due', 'credit_overdue')),
  enabled boolean NOT NULL DEFAULT false,
  -- Texto da filial; vazio usa o padrão (app.whatsapp_notice_default). Fica como foi escrito.
  template text CONSTRAINT branch_whatsapp_notice_template_check CHECK (length(btrim(template)) BETWEEN 1 AND 1000),
  -- Avisos do crediário: quantos dias antes do vencimento (credit_due) ou depois (credit_overdue).
  days integer[] NOT NULL DEFAULT '{}' CONSTRAINT branch_whatsapp_notice_days_check CHECK (cardinality(days) <= 5),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX branch_whatsapp_notice_kind_key ON branch_whatsapp_notice (branch_id, kind) WHERE deleted_at IS NULL;
CREATE INDEX branch_whatsapp_notice_economic_group_id_idx ON branch_whatsapp_notice (economic_group_id);
CALL app.apply_table_standard('public.branch_whatsapp_notice');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_whatsapp_notice
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'kind');
CREATE POLICY branch_whatsapp_notice_select ON branch_whatsapp_notice FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('whatsapp.manage'))::uuid[]));
CREATE VIEW v_branch_whatsapp_notice WITH (security_invoker = true) AS SELECT * FROM branch_whatsapp_notice WHERE deleted_at IS NULL;
GRANT SELECT ON branch_whatsapp_notice, v_branch_whatsapp_notice TO farmaerp_app;

-- A fila ganha os tipos novos, de quem é a mensagem e a origem (para não repetir e para conferir
-- de novo na hora de enviar): source_id é a nota (sale_invoice) ou a conta do crediário (credit_*);
-- reference_date é o vencimento avisado.
ALTER TABLE whatsapp_message DROP CONSTRAINT whatsapp_message_kind_check;
ALTER TABLE whatsapp_message ADD CONSTRAINT whatsapp_message_kind_check CHECK (kind IN ('test', 'sale_invoice', 'credit_due', 'credit_overdue'));
ALTER TABLE whatsapp_message ADD COLUMN customer_id uuid REFERENCES customer (id);
ALTER TABLE whatsapp_message ADD COLUMN source_id uuid;
ALTER TABLE whatsapp_message ADD COLUMN reference_date date;
ALTER TABLE whatsapp_message ADD COLUMN dedupe_key text CONSTRAINT whatsapp_message_dedupe_key_check CHECK (length(dedupe_key) BETWEEN 1 AND 120);
CREATE UNIQUE INDEX whatsapp_message_dedupe_key ON whatsapp_message (branch_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX whatsapp_message_customer_idx ON whatsapp_message (customer_id) WHERE customer_id IS NOT NULL;

INSERT INTO routine (code, kind, run_at) VALUES ('whatsapp_notices', 'daily', '03:50');

-- ===== Textos =====

-- Texto padrão de cada tipo. Campos: {cliente} (primeiro nome), {filial}, {valor}, {nota}
-- (endereço de consulta ou chave de acesso) e {vencimento}.
CREATE FUNCTION app.whatsapp_notice_default(p_kind text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_kind
    WHEN 'sale_invoice' THEN 'Olá, {cliente}! Obrigado pela compra na {filial}. Valor: {valor}. Sua nota fiscal: {nota}'
    WHEN 'credit_due' THEN 'Olá, {cliente}! Lembrete da {filial}: seu crediário de {valor} vence em {vencimento}. Se já pagou, desconsidere este aviso.'
    WHEN 'credit_overdue' THEN 'Olá, {cliente}! Seu crediário de {valor} na {filial} venceu em {vencimento}. Passe na loja para regularizar. Se já pagou, desconsidere este aviso.'
  END
$$;

CREATE FUNCTION app.whatsapp_notice_default_days(p_kind text) RETURNS integer[]
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_kind WHEN 'credit_due' THEN ARRAY[3] WHEN 'credit_overdue' THEN ARRAY[1, 7] ELSE ARRAY[]::integer[] END
$$;

-- 1234.5 → R$ 1.234,50
CREATE FUNCTION app.whatsapp_money(p_value numeric) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT 'R$ ' || pg_catalog.translate(pg_catalog.to_char(p_value, 'FM999G999G990D00'), ',.', '.,')
$$;

-- Troca cada {campo} do texto pelo valor. Campo desconhecido fica como está.
CREATE FUNCTION app.whatsapp_render(p_template text, p_fields jsonb) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_text text := p_template;
  v_field record;
BEGIN
  FOR v_field IN SELECT key, value FROM pg_catalog.jsonb_each_text(COALESCE(p_fields, '{}'::jsonb)) LOOP
    v_text := pg_catalog.replace(v_text, '{' || v_field.key || '}', COALESCE(v_field.value, ''));
  END LOOP;
  RETURN pg_catalog.left(pg_catalog.btrim(v_text), 4096);
END;
$$;

-- ===== Tela: o que a filial envia =====

CREATE FUNCTION app.whatsapp_notices(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
BEGIN
  RETURN (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'kind', k.kind,
             'enabled', COALESCE(n.enabled, false),
             'template', n.template,
             'default_template', app.whatsapp_notice_default(k.kind),
             'days', CASE WHEN n.id IS NULL THEN app.whatsapp_notice_default_days(k.kind) ELSE n.days END
           ) ORDER BY k.position)
      FROM (VALUES (1, 'sale_invoice'), (2, 'credit_due'), (3, 'credit_overdue')) AS k(position, kind)
      LEFT JOIN public.branch_whatsapp_notice n ON n.branch_id = v_branch.id AND n.kind = k.kind AND n.deleted_at IS NULL
  );
END;
$$;

-- Grava um tipo: {enabled, template, days}. Texto vazio volta ao padrão.
CREATE FUNCTION app.whatsapp_notice_save(p_branch_id uuid, p_kind text, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_enabled boolean;
  v_template text := NULLIF(pg_catalog.btrim(COALESCE(d ->> 'template', '')), '');
  v_days integer[];
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('sale_invoice', 'credit_due', 'credit_overdue') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tipo de mensagem do WhatsApp.';
  END IF;
  IF pg_catalog.jsonb_typeof(d -> 'enabled') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Liga e desliga da mensagem do WhatsApp.';
  END IF;
  v_enabled := (d ->> 'enabled')::boolean;
  IF pg_catalog.length(v_template) > 1000 THEN
    RAISE EXCEPTION 'A mensagem está vazia ou é longa demais.' USING ERRCODE = 'FA368', DETAIL = 'Texto da mensagem automática.';
  END IF;
  IF p_kind = 'sale_invoice' THEN
    v_days := ARRAY[]::integer[];
  ELSE
    BEGIN
      SELECT pg_catalog.array_agg(DISTINCT x.value::integer ORDER BY x.value::integer) INTO v_days
        FROM pg_catalog.jsonb_array_elements_text(d -> 'days') AS x(value);
    EXCEPTION WHEN OTHERS THEN
      v_days := NULL;
    END;
    IF v_days IS NULL OR pg_catalog.cardinality(v_days) NOT BETWEEN 1 AND 5
       OR (p_kind = 'credit_due' AND (v_days[1] < 0 OR v_days[pg_catalog.cardinality(v_days)] > 30))
       OR (p_kind = 'credit_overdue' AND (v_days[1] < 1 OR v_days[pg_catalog.cardinality(v_days)] > 90)) THEN
      RAISE EXCEPTION 'Os dias do aviso são inválidos.' USING ERRCODE = 'FA376', DETAIL = pg_catalog.format('Dias de %s.', p_kind);
    END IF;
  END IF;
  INSERT INTO public.branch_whatsapp_notice (economic_group_id, branch_id, kind, enabled, template, days)
  VALUES (app.current_user_group(), v_branch.id, p_kind, v_enabled, v_template, v_days)
  ON CONFLICT (branch_id, kind) WHERE deleted_at IS NULL
  DO UPDATE SET enabled = EXCLUDED.enabled, template = EXCLUDED.template, days = EXCLUDED.days;
END;
$$;

-- ===== Entrada na fila =====

-- Põe na fila uma mensagem automática ao cliente, se a filial envia esse tipo, tem WhatsApp, e o
-- cliente autorizou, tem telefone e não está na lista de quem não recebe. Devolve NULL quando não
-- entra (inclusive quando a mesma origem já gerou mensagem).
CREATE FUNCTION app.whatsapp_queue(
  p_branch_id uuid, p_kind text, p_customer_id uuid, p_fields jsonb, p_dedupe_key text, p_source_id uuid, p_reference_date date DEFAULT NULL
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_notice public.branch_whatsapp_notice;
  v_sender public.branch_whatsapp;
  v_customer public.customer;
  v_phone text;
  v_branch_name text;
  v_id uuid;
BEGIN
  SELECT * INTO v_notice FROM public.branch_whatsapp_notice n
   WHERE n.branch_id = p_branch_id AND n.kind = p_kind AND n.enabled AND n.deleted_at IS NULL;
  IF v_notice.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_sender FROM public.branch_whatsapp w WHERE w.branch_id = p_branch_id AND w.deleted_at IS NULL;
  IF v_sender.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_customer FROM public.customer c
   WHERE c.id = p_customer_id AND c.economic_group_id = v_notice.economic_group_id AND c.deleted_at IS NULL;
  v_phone := app.whatsapp_phone(v_customer.phone);
  IF v_customer.id IS NULL OR v_phone IS NULL OR NOT app.whatsapp_consent(v_customer.id)
     OR app.whatsapp_is_blocked(v_notice.economic_group_id, v_phone) THEN
    RETURN NULL;
  END IF;
  SELECT b.name INTO v_branch_name FROM public.branch b WHERE b.id = p_branch_id;
  INSERT INTO public.whatsapp_message (
    economic_group_id, branch_id, sender_branch_id, kind, to_phone, to_name, body, customer_id, source_id, reference_date, dedupe_key)
  VALUES (
    v_notice.economic_group_id, p_branch_id, COALESCE(v_sender.uses_branch_id, p_branch_id), p_kind, v_phone,
    pg_catalog.left(v_customer.name, 120),
    app.whatsapp_render(COALESCE(v_notice.template, app.whatsapp_notice_default(p_kind)), COALESCE(p_fields, '{}'::jsonb) || pg_catalog.jsonb_build_object(
      'cliente', pg_catalog.initcap(pg_catalog.split_part(pg_catalog.btrim(v_customer.name), ' ', 1)),
      'filial', pg_catalog.initcap(v_branch_name))),
    v_customer.id, p_source_id, p_reference_date, p_dedupe_key)
  ON CONFLICT (branch_id, kind, dedupe_key) WHERE dedupe_key IS NOT NULL AND deleted_at IS NULL DO NOTHING
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.whatsapp_queue(uuid, text, uuid, jsonb, text, uuid, date) FROM PUBLIC;

-- A nota da venda foi autorizada: o cliente recebe o resumo e onde consultar a nota. Só entra na
-- fila com o número da filial conectado (nota de dias atrás não interessa a ninguém). Um problema
-- aqui nunca impede a nota de ser gravada.
CREATE FUNCTION app.queue_sale_whatsapp() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sale public.sale;
  v_link text;
BEGIN
  IF NEW.status <> 'authorized' OR NEW.deleted_at IS NOT NULL OR (TG_OP = 'UPDATE' AND OLD.status = 'authorized') THEN
    RETURN NULL;
  END IF;
  BEGIN
    SELECT * INTO v_sale FROM public.sale s WHERE s.id = NEW.sale_id AND s.deleted_at IS NULL;
    IF v_sale.customer_id IS NULL OR NOT EXISTS (
      SELECT 1 FROM public.branch_whatsapp w
        JOIN public.branch_whatsapp s ON s.branch_id = COALESCE(w.uses_branch_id, w.branch_id) AND s.deleted_at IS NULL
       WHERE w.branch_id = NEW.branch_id AND w.deleted_at IS NULL AND s.status = 'connected'
    ) THEN
      RETURN NULL;
    END IF;
    -- NFC-e: o endereço do QR Code, que abre a nota na Sefaz. Sem ele (NF-e), a chave de acesso.
    v_link := pg_catalog.left(pg_catalog.replace(
      pg_catalog.substring(NEW.xml, '<qrCode>(?:<!\[CDATA\[)?\s*(https?://[^\s<\]]+)'), '&amp;', '&'), 600);
    PERFORM app.whatsapp_queue(NEW.branch_id, 'sale_invoice', v_sale.customer_id, pg_catalog.jsonb_build_object(
      'valor', app.whatsapp_money(v_sale.total),
      'nota', COALESCE(v_link, 'chave de acesso ' || NEW.access_key)), NEW.id::text, NEW.id);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING 'Mensagem de WhatsApp da nota % não entrou na fila (%).', NEW.id, SQLSTATE;
  END;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.queue_sale_whatsapp() FROM PUBLIC;
CREATE TRIGGER queue_sale_whatsapp AFTER INSERT OR UPDATE OF status ON fiscal_document
  FOR EACH ROW EXECUTE FUNCTION app.queue_sale_whatsapp();

-- Quanto continua em aberto (valor original) das parcelas de uma conta com um vencimento.
CREATE FUNCTION app.whatsapp_credit_open(p_account_id uuid, p_due_date date) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(GREATEST(i.amount - COALESCE((
           SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al
            WHERE al.installment_id = i.id AND al.deleted_at IS NULL), 0), 0)), 0)
    FROM public.credit_installment i
   WHERE i.account_id = p_account_id AND i.due_date = p_due_date AND i.deleted_at IS NULL
$$;
REVOKE ALL ON FUNCTION app.whatsapp_credit_open(uuid, date) FROM PUBLIC;

-- Rotina diária: avisos do crediário do dia, pela filial da conta do cliente. Uma mensagem por
-- cliente e vencimento (somando as parcelas daquele dia), nos dias que a filial escolheu. Devolve
-- {read, changed}: vencimentos conferidos e mensagens que entraram na fila.
CREATE FUNCTION app.whatsapp_credit_notices(p_today date DEFAULT app.credit_today()) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_read integer := 0;
  v_changed integer := 0;
BEGIN
  PERFORM app.require_whatsapp_worker();
  FOR v_row IN
    SELECT n.branch_id, n.kind, d.days, a.id AS account_id, a.customer_id, i.due_date
      FROM public.branch_whatsapp_notice n
      CROSS JOIN LATERAL pg_catalog.unnest(n.days) AS d(days)
      JOIN public.credit_account a ON a.home_branch_id = n.branch_id AND a.deleted_at IS NULL
      JOIN public.credit_installment i ON i.account_id = a.id AND i.deleted_at IS NULL
       AND i.due_date = CASE n.kind WHEN 'credit_due' THEN p_today + d.days ELSE p_today - d.days END
     WHERE n.enabled AND n.deleted_at IS NULL AND n.kind IN ('credit_due', 'credit_overdue')
     GROUP BY n.branch_id, n.kind, d.days, a.id, a.customer_id, i.due_date
     ORDER BY n.branch_id, a.id, i.due_date
  LOOP
    v_read := v_read + 1;
    CONTINUE WHEN app.whatsapp_credit_open(v_row.account_id, v_row.due_date) <= 0;
    IF app.whatsapp_queue(v_row.branch_id, v_row.kind, v_row.customer_id, pg_catalog.jsonb_build_object(
         'valor', app.whatsapp_money(app.whatsapp_credit_open(v_row.account_id, v_row.due_date)),
         'vencimento', pg_catalog.to_char(v_row.due_date, 'DD/MM/YYYY')),
         v_row.account_id::text || ':' || v_row.due_date::text || ':' || v_row.days::text, v_row.account_id, v_row.due_date) IS NOT NULL THEN
      v_changed := v_changed + 1;
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('read', v_read, 'changed', v_changed);
END;
$$;

-- A rodada de envio confere de novo as mensagens automáticas antes de entregar a da vez.
CREATE OR REPLACE FUNCTION app.whatsapp_claim(p_now timestamptz DEFAULT now())
RETURNS TABLE (id uuid, instance_name text, to_phone text, body text)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_sender public.branch_whatsapp;
  v_message public.whatsapp_message;
  v_clock time := (p_now AT TIME ZONE 'America/Sao_Paulo')::time;
  v_today timestamptz := (app.routine_day(p_now)::timestamp AT TIME ZONE 'America/Sao_Paulo');
BEGIN
  PERFORM app.require_whatsapp_worker();
  -- Quem pediu para não receber depois de a mensagem entrar na fila.
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O número pediu para não receber mensagens'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND app.whatsapp_is_blocked(m.economic_group_id, m.to_phone);
  -- Mensagens automáticas: o que mudou desde que entraram na fila.
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O cliente retirou a autorização'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.customer_id IS NOT NULL AND NOT app.whatsapp_consent(m.customer_id);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'A nota foi cancelada'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind = 'sale_invoice'
     AND NOT EXISTS (SELECT 1 FROM public.fiscal_document d WHERE d.id = m.source_id AND d.status = 'authorized' AND d.deleted_at IS NULL);
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'O crediário já foi pago'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind IN ('credit_due', 'credit_overdue')
     AND app.whatsapp_credit_open(m.source_id, m.reference_date) <= 0;
  UPDATE public.whatsapp_message m SET status = 'canceled', last_error = 'Passou do prazo de envio'
   WHERE m.status = 'pending' AND m.deleted_at IS NULL AND m.kind <> 'test' AND m.created_at < p_now - interval '48 hours';
  FOR v_sender IN
    SELECT w.* FROM public.branch_whatsapp w
     WHERE w.deleted_at IS NULL AND w.uses_branch_id IS NULL AND w.status = 'connected'
       AND (w.paused_until IS NULL OR w.paused_until <= p_now)
       AND v_clock >= w.window_start AND v_clock < w.window_end
     ORDER BY w.id
     FOR UPDATE SKIP LOCKED
  LOOP
    CONTINUE WHEN EXISTS (
      SELECT 1 FROM public.whatsapp_message m
       WHERE m.sender_branch_id = v_sender.branch_id AND m.last_attempt_at > p_now - pg_catalog.make_interval(secs => v_sender.interval_seconds));
    CONTINUE WHEN app.whatsapp_sent_since(v_sender.branch_id, p_now - interval '1 hour') >= v_sender.hourly_limit
               OR app.whatsapp_sent_since(v_sender.branch_id, v_today) >= v_sender.daily_limit;
    SELECT * INTO v_message FROM public.whatsapp_message m
     WHERE m.sender_branch_id = v_sender.branch_id AND m.status = 'pending' AND m.deleted_at IS NULL AND m.next_attempt_at <= p_now
     ORDER BY m.next_attempt_at, m.id LIMIT 1
     FOR UPDATE SKIP LOCKED;
    CONTINUE WHEN v_message.id IS NULL;
    UPDATE public.whatsapp_message m
       SET attempts = m.attempts + 1, last_attempt_at = p_now,
           next_attempt_at = p_now + pg_catalog.make_interval(mins => LEAST(5 * (m.attempts + 1), 60))
     WHERE m.id = v_message.id;
    id := v_message.id;
    instance_name := v_sender.instance_name;
    to_phone := v_message.to_phone;
    body := v_message.body;
    RETURN NEXT;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION app.whatsapp_notices(uuid), app.whatsapp_notice_save(uuid, text, jsonb), app.whatsapp_credit_notices(date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_notices(uuid), app.whatsapp_notice_save(uuid, text, jsonb), app.whatsapp_credit_notices(date),
  app.whatsapp_notice_default(text), app.whatsapp_notice_default_days(text), app.whatsapp_money(numeric), app.whatsapp_render(text, jsonb) TO farmaerp_app;
