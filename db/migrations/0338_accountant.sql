-- Contador e envio automático dos XML (pedido de 24/12/2026; entrega 2 da exportação de XML).
--
-- 1. accountant: o contador de cada empresa (CNPJ): escritório, CNPJ ou CPF, CRC, telefone e os
--    e-mails que recebem os arquivos; se o envio é automático, em que dia do mês e quais tipos.
-- 2. accountant_dispatch: cada envio (um mês de uma empresa). Nasce junto com uma exportação de XML
--    de origem 'accountant' (0337), que sai em partes de até 15 MB; quando ela fica pronta, a rotina
--    de e-mail manda uma mensagem por parte, pela conta de e-mail de uma filial da empresa.
-- 3. Rotina diária accountant_xml (04:40): no dia configurado (ou depois, se a rotina não rodou
--    no dia), cria o envio do mês anterior de cada empresa com envio automático. Uma vez por mês.
-- 4. Permissão accountant.manage: vale para a empresa quando a pessoa a tem em todas as filiais dela.
-- Os dados do contador são pessoais: nunca vão para o log.

INSERT INTO permission (code, module, name) VALUES
  ('accountant.manage', 'Fiscal', 'Cadastrar o contador e enviar os XML a ele');

INSERT INTO routine (code, kind, run_at) VALUES ('accountant_xml', 'daily', '04:40');
INSERT INTO routine (code, kind) VALUES ('accountant_mail', 'continuous');

CREATE TABLE accountant (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  company_id uuid NOT NULL REFERENCES company (id),
  name text NOT NULL CONSTRAINT accountant_name_check CHECK (length(btrim(name)) BETWEEN 2 AND 120 AND name = upper(name)),
  -- CNPJ do escritório ou CPF do contador, só os dígitos.
  document text CONSTRAINT accountant_document_check CHECK (
    document IS NULL OR (length(document) = 11 AND app.is_valid_cpf(document)) OR (length(document) = 14 AND app.is_valid_cnpj(document))),
  crc text CONSTRAINT accountant_crc_check CHECK (length(btrim(crc)) BETWEEN 3 AND 30 AND crc = upper(crc)),
  phone text CONSTRAINT accountant_phone_check CHECK (phone ~ '^[0-9]{10,11}$'),
  emails text[] NOT NULL CONSTRAINT accountant_emails_check CHECK (cardinality(emails) BETWEEN 1 AND 5),
  auto_send boolean NOT NULL DEFAULT false,
  -- Até o dia 28: existe em todo mês.
  send_day smallint NOT NULL DEFAULT 1 CONSTRAINT accountant_send_day_check CHECK (send_day BETWEEN 1 AND 28),
  kinds text[] NOT NULL DEFAULT ARRAY['events', 'imported', 'nfce', 'nfe', 'purchases', 'sefaz']
    CONSTRAINT accountant_kinds_check CHECK (
      cardinality(kinds) BETWEEN 1 AND 6 AND kinds <@ ARRAY['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported']),
  -- Filial cuja conta de e-mail envia. Vazio: a primeira filial da empresa com e-mail configurado.
  sender_branch_id uuid REFERENCES branch (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX accountant_company_key ON accountant (company_id) WHERE deleted_at IS NULL;
CREATE INDEX accountant_economic_group_id_idx ON accountant (economic_group_id);
CREATE INDEX accountant_sender_branch_id_idx ON accountant (sender_branch_id);
CALL app.apply_table_standard('public.accountant');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON accountant
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'company_id');
CREATE POLICY accountant_select ON accountant FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_accountant WITH (security_invoker = true) AS SELECT * FROM accountant WHERE deleted_at IS NULL;
GRANT SELECT ON accountant, v_accountant TO farmaerp_app;

CREATE TABLE accountant_dispatch (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  company_id uuid NOT NULL REFERENCES company (id),
  accountant_id uuid NOT NULL REFERENCES accountant (id),
  -- Primeiro dia do mês enviado.
  period date NOT NULL CONSTRAINT accountant_dispatch_period_check CHECK (extract(day FROM period) = 1),
  xml_export_id uuid NOT NULL REFERENCES xml_export (id),
  -- schedule: a rotina do mês. manual: "Enviar agora" na retaguarda.
  trigger text NOT NULL CONSTRAINT accountant_dispatch_trigger_check CHECK (trigger IN ('schedule', 'manual')),
  -- preparing: esperando o arquivo ou a próxima tentativa. empty: não havia documento no mês.
  status text NOT NULL DEFAULT 'preparing' CONSTRAINT accountant_dispatch_status_check CHECK (status IN ('preparing', 'sending', 'sent', 'empty', 'failed')),
  -- Para quem foi, como estava no cadastro na hora do pedido.
  to_addresses text[] NOT NULL CONSTRAINT accountant_dispatch_to_check CHECK (cardinality(to_addresses) BETWEEN 1 AND 5),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT accountant_dispatch_attempts_check CHECK (attempts BETWEEN 0 AND 10),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_at timestamptz,
  -- Partes já enviadas: uma nova tentativa continua de onde parou, sem repetir e-mail.
  parts_sent integer NOT NULL DEFAULT 0 CONSTRAINT accountant_dispatch_parts_sent_check CHECK (parts_sent BETWEEN 0 AND 100000),
  last_error text CONSTRAINT accountant_dispatch_error_check CHECK (length(last_error) <= 300),
  requested_by uuid REFERENCES user_account (id),
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT accountant_dispatch_finished_check CHECK ((status IN ('sent', 'empty', 'failed')) = (finished_at IS NOT NULL)),
  CONSTRAINT accountant_dispatch_requester_check CHECK ((trigger = 'manual') = (requested_by IS NOT NULL))
);
-- A rotina envia cada mês de cada empresa uma vez só.
CREATE UNIQUE INDEX accountant_dispatch_schedule_key ON accountant_dispatch (company_id, period) WHERE trigger = 'schedule' AND deleted_at IS NULL;
CREATE INDEX accountant_dispatch_company_idx ON accountant_dispatch (company_id, created_at DESC);
CREATE INDEX accountant_dispatch_open_idx ON accountant_dispatch (next_attempt_at) WHERE status IN ('preparing', 'sending') AND deleted_at IS NULL;
CREATE INDEX accountant_dispatch_economic_group_id_idx ON accountant_dispatch (economic_group_id);
CREATE INDEX accountant_dispatch_accountant_id_idx ON accountant_dispatch (accountant_id);
CREATE INDEX accountant_dispatch_xml_export_id_idx ON accountant_dispatch (xml_export_id);
CREATE INDEX accountant_dispatch_requested_by_idx ON accountant_dispatch (requested_by);
CALL app.apply_table_standard('public.accountant_dispatch');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON accountant_dispatch
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'company_id', 'accountant_id', 'period', 'xml_export_id', 'trigger', 'to_addresses', 'requested_by', 'deleted_at');
CREATE POLICY accountant_dispatch_select ON accountant_dispatch FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_accountant_dispatch WITH (security_invoker = true) AS SELECT * FROM accountant_dispatch WHERE deleted_at IS NULL;
GRANT SELECT ON accountant_dispatch, v_accountant_dispatch TO farmaerp_app;

-- Empresas do grupo em que a pessoa cuida do contador: a permissão em todas as filiais da empresa.
CREATE FUNCTION app.accountant_company_ids() RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.array_agg(c.id), ARRAY[]::uuid[])
    FROM public.company c
   WHERE c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL
     AND EXISTS (SELECT 1 FROM public.branch b WHERE b.company_id = c.id AND b.deleted_at IS NULL)
     AND NOT EXISTS (SELECT 1 FROM public.branch b
                      WHERE b.company_id = c.id AND b.deleted_at IS NULL
                        AND NOT b.id = ANY (app.permitted_branch_ids('accountant.manage')))
$$;

-- Conta de e-mail que envia pela empresa: a da filial escolhida ou, sem escolha (ou sem conta nela),
-- a da primeira filial com conta e senha. Conta com a senha recusada há pouco espera 6 horas.
CREATE FUNCTION app.accountant_sender(p_company_id uuid, p_preferred uuid) RETURNS public.branch_mail_account
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT a.* FROM public.branch_mail_account a
    JOIN public.branch b ON b.id = a.branch_id
   WHERE b.company_id = p_company_id AND b.deleted_at IS NULL AND a.deleted_at IS NULL AND a.encrypted_password IS NOT NULL
     AND (a.auth_failed_at IS NULL OR a.auth_failed_at < pg_catalog.now() - interval '6 hours')
   ORDER BY (a.branch_id = p_preferred) DESC NULLS LAST, b.name, b.id
   LIMIT 1
$$;

-- E-mails informados (texto livre, um por linha ou separados por vírgula ou ponto e vírgula).
CREATE FUNCTION app.accountant_emails(p_emails jsonb) RETURNS text[]
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_emails text[];
BEGIN
  IF p_emails IS NULL OR pg_catalog.jsonb_typeof(p_emails) <> 'array' THEN
    RAISE EXCEPTION 'Informe ao menos um e-mail válido do contador.' USING ERRCODE = 'FA425', DETAIL = 'E-mails do contador.';
  END IF;
  SELECT pg_catalog.array_agg(x.email ORDER BY x.position) INTO v_emails
    FROM (SELECT DISTINCT ON (pg_catalog.lower(pg_catalog.btrim(e.value))) pg_catalog.lower(pg_catalog.btrim(e.value)) AS email, e.position
            FROM pg_catalog.jsonb_array_elements_text(p_emails) WITH ORDINALITY AS e (value, position)
           WHERE pg_catalog.btrim(e.value) <> ''
           ORDER BY pg_catalog.lower(pg_catalog.btrim(e.value)), e.position) x;
  IF v_emails IS NULL OR pg_catalog.cardinality(v_emails) > 5
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_emails) AS m
                 WHERE pg_catalog.length(m) > 254 OR m !~ '^[a-z0-9._%+-]+@[a-z0-9-]+(\.[a-z0-9-]+)*\.[a-z]{2,}$') THEN
    RAISE EXCEPTION 'Informe ao menos um e-mail válido do contador.' USING ERRCODE = 'FA425', DETAIL = 'E-mails do contador.';
  END IF;
  RETURN v_emails;
END;
$$;

-- Tela Fiscal › Contador: cada empresa com o contador, as filiais que podem enviar e os últimos envios.
CREATE FUNCTION app.accountant_list() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_companies uuid[] := app.accountant_company_ids();
BEGIN
  IF pg_catalog.cardinality(v_companies) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Contador sem accountant.manage.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'companies', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'name', COALESCE(c.trade_name, c.legal_name), 'cnpj_root', c.cnpj_root,
               'accountant', (SELECT pg_catalog.jsonb_build_object(
                                'name', a.name, 'document', a.document, 'crc', a.crc, 'phone', a.phone, 'emails', a.emails,
                                'auto_send', a.auto_send, 'send_day', a.send_day, 'kinds', a.kinds, 'sender_branch_id', a.sender_branch_id)
                                FROM public.accountant a WHERE a.company_id = c.id AND a.deleted_at IS NULL),
               -- Filiais com conta de e-mail pronta para enviar.
               'senders', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name, 'address', m.address) ORDER BY b.name, b.id)
                                      FROM public.branch b JOIN public.branch_mail_account m ON m.branch_id = b.id AND m.deleted_at IS NULL AND m.encrypted_password IS NOT NULL
                                     WHERE b.company_id = c.id AND b.deleted_at IS NULL), '[]'::jsonb),
               'dispatches', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', d.id, 'period', d.period, 'trigger', d.trigger, 'status', d.status, 'to', d.to_addresses,
                          'documents', e.documents, 'parts', e.parts, 'parts_sent', d.parts_sent, 'bytes', e.bytes, 'export_status', e.status,
                          'last_error', d.last_error, 'attempts', d.attempts, 'user_name', u.name, 'created_at', d.created_at, 'finished_at', d.finished_at)
                        ORDER BY d.created_at DESC, d.id DESC)
                   FROM (SELECT x.* FROM public.accountant_dispatch x WHERE x.company_id = c.id AND x.deleted_at IS NULL
                          ORDER BY x.created_at DESC, x.id DESC LIMIT 24) d
                   JOIN public.xml_export e ON e.id = d.xml_export_id
                   LEFT JOIN public.user_account u ON u.id = d.requested_by), '[]'::jsonb))
             ORDER BY COALESCE(c.trade_name, c.legal_name), c.id)
        FROM public.company c WHERE c.id = ANY (v_companies)));
END;
$$;

-- Grava o contador da empresa (cria ou altera).
CREATE FUNCTION app.accountant_save(p_company_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_name text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_data ->> 'name', '')));
  v_document text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'document', ''), '[^0-9]', '', 'g'), '');
  v_crc text := NULLIF(pg_catalog.upper(pg_catalog.btrim(COALESCE(p_data ->> 'crc', ''))), '');
  v_phone text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'phone', ''), '[^0-9]', '', 'g'), '');
  v_emails text[];
  v_kinds text[];
  v_day integer;
  v_sender uuid;
BEGIN
  IF p_company_id IS NULL OR NOT p_company_id = ANY (app.accountant_company_ids()) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Contador sem accountant.manage na empresa.';
  END IF;
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) <> 'object' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Dados do contador.';
  END IF;
  v_emails := app.accountant_emails(p_data -> 'emails');
  SELECT pg_catalog.array_agg(DISTINCT k ORDER BY k) INTO v_kinds
    FROM pg_catalog.jsonb_array_elements_text(CASE WHEN pg_catalog.jsonb_typeof(p_data -> 'kinds') = 'array' THEN p_data -> 'kinds' ELSE '[]'::jsonb END) AS k;
  v_day := CASE WHEN p_data ->> 'send_day' ~ '^[0-9]{1,2}$' THEN (p_data ->> 'send_day')::integer END;
  v_sender := CASE WHEN p_data ->> 'sender_branch_id' ~ '^[0-9a-f-]{36}$' THEN (p_data ->> 'sender_branch_id')::uuid END;
  IF pg_catalog.length(v_name) NOT BETWEEN 2 AND 120
     OR (v_document IS NOT NULL AND NOT ((pg_catalog.length(v_document) = 11 AND app.is_valid_cpf(v_document))
                                         OR (pg_catalog.length(v_document) = 14 AND app.is_valid_cnpj(v_document))))
     OR (v_crc IS NOT NULL AND pg_catalog.length(v_crc) NOT BETWEEN 3 AND 30)
     OR (v_phone IS NOT NULL AND v_phone !~ '^[0-9]{10,11}$')
     OR v_kinds IS NULL OR NOT v_kinds <@ ARRAY['nfce', 'nfe', 'events', 'purchases', 'sefaz', 'imported']
     OR v_day IS NULL OR v_day NOT BETWEEN 1 AND 28
     OR pg_catalog.jsonb_typeof(p_data -> 'auto_send') IS DISTINCT FROM 'boolean'
     OR (v_sender IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = v_sender AND b.company_id = p_company_id AND b.deleted_at IS NULL)) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Dados do contador.';
  END IF;
  UPDATE public.accountant
     SET name = v_name, document = v_document, crc = v_crc, phone = v_phone, emails = v_emails,
         auto_send = (p_data -> 'auto_send')::boolean, send_day = v_day, kinds = v_kinds, sender_branch_id = v_sender
   WHERE company_id = p_company_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    INSERT INTO public.accountant (economic_group_id, company_id, name, document, crc, phone, emails, auto_send, send_day, kinds, sender_branch_id)
    VALUES (app.current_user_group(), p_company_id, v_name, v_document, v_crc, v_phone, v_emails, (p_data -> 'auto_send')::boolean, v_day, v_kinds, v_sender);
  END IF;
END;
$$;

-- Cria o envio de um mês: a exportação (em partes que cabem no e-mail) e o registro do envio.
CREATE FUNCTION app.accountant_dispatch_create(p_accountant public.accountant, p_period date, p_trigger text, p_user uuid) RETURNS uuid
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_branches uuid[];
  v_export uuid;
  v_id uuid;
BEGIN
  SELECT pg_catalog.array_agg(b.id ORDER BY b.id) INTO v_branches FROM public.branch b WHERE b.company_id = p_accountant.company_id AND b.deleted_at IS NULL;
  INSERT INTO public.xml_export (economic_group_id, company_id, branch_ids, date_from, date_to, kinds, origin)
  VALUES (p_accountant.economic_group_id, p_accountant.company_id, v_branches, p_period, (p_period + interval '1 month' - interval '1 day')::date, p_accountant.kinds, 'accountant')
  RETURNING id INTO v_export;
  INSERT INTO public.accountant_dispatch (economic_group_id, company_id, accountant_id, period, xml_export_id, trigger, to_addresses, requested_by)
  VALUES (p_accountant.economic_group_id, p_accountant.company_id, p_accountant.id, p_period, v_export, p_trigger, p_accountant.emails, p_user)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- "Enviar agora": manda (ou manda de novo) um mês já fechado ou o mês corrente.
CREATE FUNCTION app.accountant_send_now(p_company_id uuid, p_period date) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_accountant public.accountant;
BEGIN
  IF p_company_id IS NULL OR NOT p_company_id = ANY (app.accountant_company_ids()) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Contador sem accountant.manage na empresa.';
  END IF;
  IF p_period IS NULL OR pg_catalog.date_part('day', p_period) <> 1 OR p_period > v_today OR p_period < DATE '2000-01-01' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Mês do envio ao contador.';
  END IF;
  SELECT a.* INTO v_accountant FROM public.accountant a WHERE a.company_id = p_company_id AND a.deleted_at IS NULL FOR UPDATE;
  IF v_accountant.id IS NULL THEN
    RAISE EXCEPTION 'Cadastre o contador da empresa antes de enviar.' USING ERRCODE = 'FA428', DETAIL = 'Empresa sem contador.';
  END IF;
  IF (app.accountant_sender(p_company_id, v_accountant.sender_branch_id)).id IS NULL THEN
    RAISE EXCEPTION 'A empresa não tem filial com e-mail configurado para enviar.' USING ERRCODE = 'FA426', DETAIL = 'Empresa sem conta de e-mail para o contador.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.accountant_dispatch d
              WHERE d.company_id = p_company_id AND d.period = p_period AND d.status IN ('preparing', 'sending') AND d.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Já existe um envio deste mês ao contador em andamento.' USING ERRCODE = 'FA427', DETAIL = 'accountant_dispatch em andamento.';
  END IF;
  RETURN app.accountant_dispatch_create(v_accountant, p_period, 'manual', app.current_user_id());
END;
$$;

-- Rotina do dia: cria o envio do mês anterior de cada empresa com envio automático, a partir do dia
-- configurado. Empresa sem conta de e-mail conta como falha e é tentada de novo no dia seguinte.
CREATE FUNCTION app.accountant_run_due(p_now timestamptz) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (COALESCE(p_now, pg_catalog.now()) AT TIME ZONE 'America/Sao_Paulo')::date;
  v_period date := (pg_catalog.date_trunc('month', v_today) - interval '1 month')::date;
  v_accountant public.accountant;
  v_read integer := 0;
  v_changed integer := 0;
  v_failed integer := 0;
BEGIN
  PERFORM app.require_mail_worker();
  FOR v_accountant IN
    SELECT a.* FROM public.accountant a
      JOIN public.company c ON c.id = a.company_id AND c.deleted_at IS NULL
     WHERE a.deleted_at IS NULL AND a.auto_send AND pg_catalog.date_part('day', v_today) >= a.send_day
       AND EXISTS (SELECT 1 FROM public.branch b WHERE b.company_id = a.company_id AND b.deleted_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM public.accountant_dispatch d
                        WHERE d.company_id = a.company_id AND d.period = v_period AND d.trigger = 'schedule' AND d.deleted_at IS NULL)
     ORDER BY a.id
  LOOP
    v_read := v_read + 1;
    IF (app.accountant_sender(v_accountant.company_id, v_accountant.sender_branch_id)).id IS NULL THEN
      v_failed := v_failed + 1;
    ELSE
      PERFORM app.accountant_dispatch_create(v_accountant, v_period, 'schedule', NULL);
      v_changed := v_changed + 1;
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('read', v_read, 'changed', v_changed, 'failed', v_failed);
END;
$$;

-- Rotina de e-mail: fecha os envios cujo arquivo falhou ou veio vazio e pega o próximo pronto para
-- enviar, com a conta de e-mail que envia. Um envio parado no meio volta depois de 30 minutos.
CREATE FUNCTION app.accountant_dispatch_claim()
RETURNS TABLE (id uuid, export_id uuid, company_name text, period text, to_addresses text[], parts integer, parts_sent integer, documents integer, file_names text[],
               branch_id uuid, from_address text, smtp_host text, smtp_port integer, encrypted_password bytea)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_dispatch public.accountant_dispatch;
  v_export public.xml_export;
  v_account public.branch_mail_account;
  v_root text;
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.accountant_dispatch d SET status = 'failed', finished_at = pg_catalog.now(), last_error = 'O arquivo dos XML não pôde ser montado'
    FROM public.xml_export e
   WHERE e.id = d.xml_export_id AND d.status = 'preparing' AND d.deleted_at IS NULL AND e.status IN ('failed', 'expired');
  UPDATE public.accountant_dispatch d SET status = 'empty', finished_at = pg_catalog.now(), last_error = NULL
    FROM public.xml_export e
   WHERE e.id = d.xml_export_id AND d.status = 'preparing' AND d.deleted_at IS NULL AND e.status = 'done' AND e.parts = 0;
  UPDATE public.accountant_dispatch d SET status = 'failed', finished_at = pg_catalog.now(), last_error = COALESCE(d.last_error, 'O envio não terminou')
   WHERE d.status = 'sending' AND d.attempts >= 3 AND d.locked_at < pg_catalog.now() - interval '30 minutes' AND d.deleted_at IS NULL;

  SELECT d.* INTO v_dispatch FROM public.accountant_dispatch d
    JOIN public.xml_export e ON e.id = d.xml_export_id
   WHERE d.deleted_at IS NULL AND e.status = 'done' AND e.parts > 0
     AND ((d.status = 'preparing' AND d.next_attempt_at <= pg_catalog.now())
          OR (d.status = 'sending' AND d.locked_at < pg_catalog.now() - interval '30 minutes'))
   ORDER BY d.next_attempt_at, d.id LIMIT 1 FOR UPDATE OF d SKIP LOCKED;
  IF v_dispatch.id IS NULL THEN
    RETURN;
  END IF;
  SELECT e.* INTO v_export FROM public.xml_export e WHERE e.id = v_dispatch.xml_export_id;
  SELECT s.* INTO v_account
    FROM app.accountant_sender(v_dispatch.company_id, (SELECT a.sender_branch_id FROM public.accountant a WHERE a.id = v_dispatch.accountant_id)) s;
  IF v_account.id IS NULL THEN
    -- Sem conta agora (apagada, ou com a senha recusada): tenta de novo em 6 horas, até 3 vezes.
    UPDATE public.accountant_dispatch
       SET attempts = attempts + 1, next_attempt_at = pg_catalog.now() + interval '6 hours',
           last_error = 'A empresa não tem filial com e-mail pronto para enviar',
           status = CASE WHEN attempts + 1 >= 3 THEN 'failed' ELSE 'preparing' END,
           finished_at = CASE WHEN attempts + 1 >= 3 THEN pg_catalog.now() END
     WHERE accountant_dispatch.id = v_dispatch.id;
    RETURN;
  END IF;
  UPDATE public.accountant_dispatch SET status = 'sending', attempts = attempts + 1, locked_at = pg_catalog.now() WHERE accountant_dispatch.id = v_dispatch.id;
  SELECT c.cnpj_root INTO v_root FROM public.company c WHERE c.id = v_dispatch.company_id;
  RETURN QUERY
  SELECT v_dispatch.id, v_export.id, (SELECT COALESCE(c.trade_name, c.legal_name) FROM public.company c WHERE c.id = v_dispatch.company_id),
         v_dispatch.period::text, v_dispatch.to_addresses, v_export.parts, v_dispatch.parts_sent, v_export.documents,
         ARRAY(SELECT 'xml-' || v_root || '-' || pg_catalog.to_char(v_dispatch.period, 'YYYY-MM')
                      || CASE WHEN v_export.parts > 1 THEN '-parte-' || n || '-de-' || v_export.parts ELSE '' END || '.zip'
                 FROM pg_catalog.generate_series(1, v_export.parts) n ORDER BY n),
         v_account.branch_id, v_account.address, v_account.smtp_host, v_account.smtp_port, v_account.encrypted_password;
END;
$$;

-- Uma parte foi entregue ao servidor de e-mail.
CREATE FUNCTION app.accountant_dispatch_progress(p_id uuid, p_part integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.accountant_dispatch SET parts_sent = GREATEST(parts_sent, p_part), locked_at = pg_catalog.now()
   WHERE id = p_id AND status = 'sending' AND deleted_at IS NULL;
END;
$$;

-- Resultado do envio. Falha: nova tentativa em 30 minutos, até 3; depois fica como falha na tela.
CREATE FUNCTION app.accountant_dispatch_result(p_id uuid, p_ok boolean, p_error text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  UPDATE public.accountant_dispatch
     SET status = CASE WHEN p_ok THEN 'sent' WHEN attempts >= 3 THEN 'failed' ELSE 'preparing' END,
         finished_at = CASE WHEN p_ok OR attempts >= 3 THEN pg_catalog.now() END,
         next_attempt_at = pg_catalog.now() + interval '30 minutes',
         last_error = CASE WHEN p_ok THEN NULL ELSE pg_catalog.left(COALESCE(p_error, 'Falha no envio'), 300) END
   WHERE id = p_id AND status = 'sending' AND deleted_at IS NULL;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.accountant_list(), app.accountant_save(uuid, jsonb), app.accountant_send_now(uuid, date), app.accountant_run_due(timestamptz),
  app.accountant_dispatch_claim(), app.accountant_dispatch_progress(uuid, integer), app.accountant_dispatch_result(uuid, boolean, text)
  TO farmaerp_app;
