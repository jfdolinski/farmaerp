-- WhatsApp (entrega 1): ligação de um número por filial e fila de envio controlada.
--
-- O envio passa por um serviço próprio (Evolution API), que a API do Suri chama; aqui ficam a
-- configuração de cada filial, a fila e as regras do ritmo:
--   * branch_whatsapp: o número da filial (ligado pelo QR Code), a situação da conexão e os limites
--     (por hora, por dia, intervalo entre mensagens e horário permitido). A filial pode usar o número
--     de outra filial do grupo (uses_branch_id) em vez de ter o seu.
--   * whatsapp_message: a fila. Cada mensagem tem o destino, o texto, a situação (na fila, enviada,
--     entregue, lida, falhou, cancelada) e o motivo da falha.
--   * whatsapp_blocked_number: quem pediu para não receber. O banco recusa a mensagem na entrada e de
--     novo na hora de enviar.
-- Quem decide o que sai é o banco (app.whatsapp_claim): uma mensagem por número de cada vez, dentro
-- do horário, respeitando o intervalo e os limites. Cinco falhas seguidas pausam o número por uma
-- hora. O telefone do destino só aparece mascarado na tela e nunca vai para o log.

INSERT INTO permission (code, module, name) VALUES
  ('whatsapp.manage', 'Administração', 'Ligar o WhatsApp da filial, definir os limites e acompanhar os envios');

-- Telefone como o WhatsApp espera: só dígitos, com o código do país. Número brasileiro sem o 55
-- (DDD + número, 10 ou 11 dígitos) ganha o 55. Inválido devolve NULL.
CREATE FUNCTION app.whatsapp_phone(p_phone text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN pg_catalog.length(d) IN (10, 11) THEN '55' || d
              WHEN pg_catalog.length(d) BETWEEN 12 AND 15 THEN d END
    FROM (SELECT pg_catalog.ltrim(pg_catalog.regexp_replace(COALESCE(p_phone, ''), '[^0-9]', '', 'g'), '0') AS d) AS x
$$;

-- Telefone para mostrar na tela: o começo e os quatro últimos dígitos.
CREATE FUNCTION app.mask_phone(p_phone text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_phone IS NULL OR pg_catalog.length(p_phone) < 8 THEN NULL
              ELSE pg_catalog.left(p_phone, 4) || pg_catalog.repeat('*', pg_catalog.length(p_phone) - 8) || pg_catalog.right(p_phone, 4) END
$$;

CREATE TABLE branch_whatsapp (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Nome da conexão no serviço do WhatsApp (técnico, não muda).
  instance_name text NOT NULL CONSTRAINT branch_whatsapp_instance_name_check CHECK (instance_name ~ '^suri-[0-9a-f]{32}$'),
  -- Em vez de número próprio, usa o de outra filial do grupo.
  uses_branch_id uuid REFERENCES branch (id),
  status text NOT NULL DEFAULT 'disconnected' CONSTRAINT branch_whatsapp_status_check CHECK (status IN ('disconnected', 'connecting', 'connected')),
  status_at timestamptz NOT NULL DEFAULT now(),
  -- O número conectado (da empresa), só dígitos.
  phone text CONSTRAINT branch_whatsapp_phone_check CHECK (phone ~ '^[0-9]{8,15}$'),
  hourly_limit integer NOT NULL DEFAULT 30 CONSTRAINT branch_whatsapp_hourly_limit_check CHECK (hourly_limit BETWEEN 1 AND 200),
  daily_limit integer NOT NULL DEFAULT 200 CONSTRAINT branch_whatsapp_daily_limit_check CHECK (daily_limit BETWEEN 1 AND 2000),
  interval_seconds integer NOT NULL DEFAULT 30 CONSTRAINT branch_whatsapp_interval_seconds_check CHECK (interval_seconds BETWEEN 5 AND 3600),
  -- Horário de Brasília em que as mensagens podem sair.
  window_start time NOT NULL DEFAULT '08:00',
  window_end time NOT NULL DEFAULT '20:00',
  consecutive_failures integer NOT NULL DEFAULT 0 CONSTRAINT branch_whatsapp_consecutive_failures_check CHECK (consecutive_failures >= 0),
  paused_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT branch_whatsapp_window_check CHECK (window_start < window_end),
  CONSTRAINT branch_whatsapp_uses_branch_check CHECK (uses_branch_id IS NULL OR (uses_branch_id <> branch_id AND status = 'disconnected'))
);
CREATE UNIQUE INDEX branch_whatsapp_branch_key ON branch_whatsapp (branch_id) WHERE deleted_at IS NULL;
CREATE UNIQUE INDEX branch_whatsapp_instance_key ON branch_whatsapp (instance_name);
CREATE INDEX branch_whatsapp_economic_group_id_idx ON branch_whatsapp (economic_group_id);
CREATE INDEX branch_whatsapp_uses_branch_id_idx ON branch_whatsapp (uses_branch_id);
CALL app.apply_table_standard('public.branch_whatsapp');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_whatsapp
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'instance_name');
CREATE POLICY branch_whatsapp_select ON branch_whatsapp FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('whatsapp.manage'))::uuid[]));
CREATE VIEW v_branch_whatsapp WITH (security_invoker = true) AS SELECT * FROM branch_whatsapp WHERE deleted_at IS NULL;
GRANT SELECT ON branch_whatsapp, v_branch_whatsapp TO farmaerp_app;

CREATE TABLE whatsapp_message (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- A filial que pediu o envio e a filial dona do número por onde sai.
  branch_id uuid NOT NULL REFERENCES branch (id),
  sender_branch_id uuid NOT NULL REFERENCES branch (id),
  -- test: envio de teste pela tela. Os outros tipos entram com as mensagens automáticas.
  kind text NOT NULL CONSTRAINT whatsapp_message_kind_check CHECK (kind IN ('test')),
  requested_by uuid REFERENCES user_account (id),
  to_phone text NOT NULL CONSTRAINT whatsapp_message_to_phone_check CHECK (to_phone ~ '^[0-9]{12,15}$'),
  to_name text CONSTRAINT whatsapp_message_to_name_check CHECK (length(to_name) BETWEEN 1 AND 120),
  body text NOT NULL CONSTRAINT whatsapp_message_body_check CHECK (length(btrim(body)) BETWEEN 1 AND 4096),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT whatsapp_message_status_check CHECK (status IN ('pending', 'sent', 'delivered', 'read', 'failed', 'canceled')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT whatsapp_message_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_attempt_at timestamptz,
  last_error text CONSTRAINT whatsapp_message_last_error_check CHECK (length(last_error) <= 300),
  -- Identificação da mensagem no WhatsApp, para casar a confirmação de entrega e de leitura.
  external_id text CONSTRAINT whatsapp_message_external_id_check CHECK (length(external_id) BETWEEN 1 AND 100),
  sent_at timestamptz,
  delivered_at timestamptz,
  read_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT whatsapp_message_sent_check CHECK ((status IN ('sent', 'delivered', 'read')) = (sent_at IS NOT NULL))
);
CREATE INDEX whatsapp_message_pending_idx ON whatsapp_message (sender_branch_id, next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX whatsapp_message_sent_idx ON whatsapp_message (sender_branch_id, sent_at) WHERE sent_at IS NOT NULL;
CREATE INDEX whatsapp_message_attempt_idx ON whatsapp_message (sender_branch_id, last_attempt_at) WHERE last_attempt_at IS NOT NULL;
CREATE INDEX whatsapp_message_external_idx ON whatsapp_message (external_id) WHERE external_id IS NOT NULL;
CREATE INDEX whatsapp_message_branch_idx ON whatsapp_message (branch_id, created_at DESC);
CREATE INDEX whatsapp_message_economic_group_id_idx ON whatsapp_message (economic_group_id);
CREATE INDEX whatsapp_message_requested_by_idx ON whatsapp_message (requested_by);
CALL app.apply_table_standard('public.whatsapp_message');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON whatsapp_message
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sender_branch_id', 'kind', 'requested_by', 'to_phone', 'to_name', 'body');
-- O nome fica em maiúsculas, como no resto do banco; o texto da mensagem sai como foi escrito.
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON whatsapp_message
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('to_name');
CREATE POLICY whatsapp_message_select ON whatsapp_message FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('whatsapp.manage'))::uuid[]));
CREATE VIEW v_whatsapp_message WITH (security_invoker = true) AS SELECT * FROM whatsapp_message WHERE deleted_at IS NULL;
GRANT SELECT ON whatsapp_message, v_whatsapp_message TO farmaerp_app;

CREATE TABLE whatsapp_blocked_number (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  phone text NOT NULL CONSTRAINT whatsapp_blocked_number_phone_check CHECK (phone ~ '^[0-9]{12,15}$'),
  reason text CONSTRAINT whatsapp_blocked_number_reason_check CHECK (length(reason) BETWEEN 1 AND 200),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX whatsapp_blocked_number_phone_key ON whatsapp_blocked_number (economic_group_id, phone) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.whatsapp_blocked_number');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON whatsapp_blocked_number
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'phone');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON whatsapp_blocked_number
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE POLICY whatsapp_blocked_number_select ON whatsapp_blocked_number FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND (SELECT app.has_permission_anywhere('whatsapp.manage')));
CREATE VIEW v_whatsapp_blocked_number WITH (security_invoker = true) AS SELECT * FROM whatsapp_blocked_number WHERE deleted_at IS NULL;
GRANT SELECT ON whatsapp_blocked_number, v_whatsapp_blocked_number TO farmaerp_app;

INSERT INTO routine (code, kind) VALUES ('whatsapp', 'continuous');

-- ===== Configuração (quem tem whatsapp.manage na filial) =====

-- A configuração da filial; cria com os limites padrão na primeira vez.
CREATE FUNCTION app.whatsapp_row(p_branch public.branch) RETURNS public.branch_whatsapp
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.branch_whatsapp;
BEGIN
  INSERT INTO public.branch_whatsapp (economic_group_id, branch_id, instance_name)
  SELECT c.economic_group_id, p_branch.id, 'suri-' || pg_catalog.replace(p_branch.id::text, '-', '')
    FROM public.company c WHERE c.id = p_branch.company_id
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL DO NOTHING;
  SELECT * INTO v_row FROM public.branch_whatsapp w WHERE w.branch_id = p_branch.id AND w.deleted_at IS NULL FOR UPDATE;
  RETURN v_row;
END;
$$;

-- Antes de ligar, consultar ou desligar o número: confere a permissão e devolve o nome da conexão.
CREATE FUNCTION app.whatsapp_prepare(p_branch_id uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
  v_row public.branch_whatsapp := app.whatsapp_row(v_branch);
BEGIN
  IF v_row.uses_branch_id IS NOT NULL THEN
    RAISE EXCEPTION 'Esta filial usa o número de WhatsApp de outra filial.'
      USING ERRCODE = 'FA375', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
  END IF;
  RETURN v_row.instance_name;
END;
$$;

-- Limites e horário da filial, e de qual filial ela usa o número (ou o próprio).
CREATE FUNCTION app.whatsapp_save(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
  v_row public.branch_whatsapp := app.whatsapp_row(v_branch);
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_uses uuid;
  v_hourly integer;
  v_daily integer;
  v_interval integer;
  v_start time;
  v_end time;
BEGIN
  BEGIN
    v_uses := NULLIF(d ->> 'usesBranchId', '')::uuid;
    v_hourly := (d ->> 'hourlyLimit')::integer;
    v_daily := (d ->> 'dailyLimit')::integer;
    v_interval := (d ->> 'intervalSeconds')::integer;
    v_start := (d ->> 'windowStart')::time;
    v_end := (d ->> 'windowEnd')::time;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os limites de envio do WhatsApp são inválidos.' USING ERRCODE = 'FA369', DETAIL = 'Formato dos limites.';
  END;
  IF v_hourly IS NULL OR v_hourly NOT BETWEEN 1 AND 200 OR v_daily IS NULL OR v_daily NOT BETWEEN 1 AND 2000 OR v_daily < v_hourly
     OR v_interval IS NULL OR v_interval NOT BETWEEN 5 AND 3600 OR v_start IS NULL OR v_end IS NULL OR v_start >= v_end THEN
    RAISE EXCEPTION 'Os limites de envio do WhatsApp são inválidos.' USING ERRCODE = 'FA369', DETAIL = 'Valores dos limites.';
  END IF;
  IF v_uses IS NOT NULL THEN
    IF v_row.status <> 'disconnected' THEN
      RAISE EXCEPTION 'Desconecte o número desta filial antes de usar o de outra.' USING ERRCODE = 'FA374', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
    END IF;
    -- A outra filial precisa ser do grupo e ter número próprio (não pode, ela também, usar o de outra).
    IF v_uses = p_branch_id OR NOT EXISTS (
      SELECT 1 FROM public.branch_whatsapp w
       WHERE w.branch_id = v_uses AND w.economic_group_id = v_row.economic_group_id AND w.deleted_at IS NULL AND w.uses_branch_id IS NULL
    ) OR EXISTS (
      SELECT 1 FROM public.branch_whatsapp w WHERE w.uses_branch_id = p_branch_id AND w.deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'A filial escolhida não tem número próprio de WhatsApp.' USING ERRCODE = 'FA373', DETAIL = pg_catalog.format('Filial %s.', v_uses);
    END IF;
  END IF;
  UPDATE public.branch_whatsapp
     SET uses_branch_id = v_uses, hourly_limit = v_hourly, daily_limit = v_daily, interval_seconds = v_interval,
         window_start = v_start, window_end = v_end
   WHERE id = v_row.id;
END;
$$;

-- Tira a pausa do número (depois de conferir por que as mensagens falharam).
CREATE FUNCTION app.whatsapp_resume(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
BEGIN
  UPDATE public.branch_whatsapp SET paused_until = NULL, consecutive_failures = 0
   WHERE branch_id = v_branch.id AND deleted_at IS NULL;
END;
$$;

-- Envios com sucesso de um número desde um momento.
CREATE FUNCTION app.whatsapp_sent_since(p_sender_branch_id uuid, p_since timestamptz) RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.count(*)::integer FROM public.whatsapp_message m
   WHERE m.sender_branch_id = p_sender_branch_id AND m.sent_at >= p_since
$$;

-- A tela: as filiais que a pessoa administra, com a situação do número, os limites e os números do dia.
CREATE FUNCTION app.whatsapp_branches(p_now timestamptz DEFAULT now()) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  today timestamptz := (app.routine_day(p_now)::timestamp AT TIME ZONE 'America/Sao_Paulo');
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'whatsapp.manage.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'branch_id', b.id,
             'branch_name', b.name,
             'configured', w.id IS NOT NULL,
             'uses_branch_id', w.uses_branch_id,
             'uses_branch_name', ub.name,
             -- A situação e o número são os do número por onde a filial envia.
             'status', COALESCE(s.status, 'disconnected'),
             'status_at', s.status_at,
             'phone', s.phone,
             'paused_until', CASE WHEN s.paused_until > p_now THEN s.paused_until END,
             'hourly_limit', COALESCE(w.hourly_limit, 30),
             'daily_limit', COALESCE(w.daily_limit, 200),
             'interval_seconds', COALESCE(w.interval_seconds, 30),
             'window_start', pg_catalog.to_char(COALESCE(w.window_start, '08:00'::time), 'HH24:MI'),
             'window_end', pg_catalog.to_char(COALESCE(w.window_end, '20:00'::time), 'HH24:MI'),
             'sent_hour', CASE WHEN s.id IS NULL THEN 0 ELSE app.whatsapp_sent_since(s.branch_id, p_now - interval '1 hour') END,
             'sent_today', CASE WHEN s.id IS NULL THEN 0 ELSE app.whatsapp_sent_since(s.branch_id, today) END,
             'pending', (SELECT pg_catalog.count(*) FROM public.whatsapp_message m
                          WHERE m.branch_id = b.id AND m.status = 'pending' AND m.deleted_at IS NULL)
           ) ORDER BY b.name)
      FROM public.branch b
      JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = app.current_user_group()
      LEFT JOIN public.branch_whatsapp w ON w.branch_id = b.id AND w.deleted_at IS NULL
      LEFT JOIN public.branch_whatsapp s ON s.branch_id = COALESCE(w.uses_branch_id, w.branch_id) AND s.deleted_at IS NULL
      LEFT JOIN public.branch ub ON ub.id = w.uses_branch_id
     WHERE b.deleted_at IS NULL AND app.has_permission('whatsapp.manage', b.id)
  ), '[]'::jsonb);
END;
$$;

-- ===== Quem não quer receber =====

CREATE FUNCTION app.whatsapp_block(p_phone text, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_phone text := app.whatsapp_phone(p_phone);
  v_id uuid;
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'whatsapp.manage.';
  END IF;
  IF v_phone IS NULL OR pg_catalog.length(pg_catalog.btrim(COALESCE(p_reason, ''))) > 200 THEN
    RAISE EXCEPTION 'O número de telefone é inválido.' USING ERRCODE = 'FA367', DETAIL = 'Bloqueio de número.';
  END IF;
  INSERT INTO public.whatsapp_blocked_number (economic_group_id, phone, reason)
  VALUES (app.current_user_group(), v_phone, NULLIF(pg_catalog.btrim(p_reason), ''))
  ON CONFLICT (economic_group_id, phone) WHERE deleted_at IS NULL DO NOTHING
  RETURNING id INTO v_id;
  IF v_id IS NULL THEN
    SELECT n.id INTO v_id FROM public.whatsapp_blocked_number n
     WHERE n.economic_group_id = app.current_user_group() AND n.phone = v_phone AND n.deleted_at IS NULL;
  END IF;
  -- O que estava na fila para esse número não sai mais.
  UPDATE public.whatsapp_message SET status = 'canceled', last_error = 'O número pediu para não receber mensagens'
   WHERE economic_group_id = app.current_user_group() AND to_phone = v_phone AND status = 'pending' AND deleted_at IS NULL;
  RETURN v_id;
END;
$$;

CREATE FUNCTION app.whatsapp_unblock(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'whatsapp.manage.';
  END IF;
  UPDATE public.whatsapp_blocked_number SET deleted_at = pg_catalog.now()
   WHERE id = p_id AND economic_group_id = app.current_user_group() AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('whatsapp_blocked_number %s.', p_id);
  END IF;
END;
$$;

-- A lista de quem não recebe. O número aparece inteiro: quem administra precisa conferir.
CREATE FUNCTION app.whatsapp_blocked() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'whatsapp.manage.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', n.id, 'phone', n.phone, 'reason', n.reason, 'created_at', n.created_at, 'author', u.name)
                                ORDER BY n.created_at DESC)
      FROM public.whatsapp_blocked_number n
      LEFT JOIN public.user_account u ON u.id = n.updated_by
     WHERE n.economic_group_id = app.current_user_group() AND n.deleted_at IS NULL
  ), '[]'::jsonb);
END;
$$;

CREATE FUNCTION app.whatsapp_is_blocked(p_group_id uuid, p_phone text) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.whatsapp_blocked_number n
                  WHERE n.economic_group_id = p_group_id AND n.phone = p_phone AND n.deleted_at IS NULL)
$$;

-- ===== Fila =====

-- Põe uma mensagem na fila da filial. Recusa número inválido, texto vazio ou longo, número que
-- pediu para não receber e filial sem WhatsApp configurado.
CREATE FUNCTION app.whatsapp_enqueue(p_branch_id uuid, p_phone text, p_name text, p_body text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch public.branch := app.require_branch_permission('whatsapp.manage', p_branch_id);
  v_row public.branch_whatsapp;
  v_phone text := app.whatsapp_phone(p_phone);
  v_name text := NULLIF(pg_catalog.btrim(COALESCE(p_name, '')), '');
  v_id uuid;
BEGIN
  SELECT * INTO v_row FROM public.branch_whatsapp w WHERE w.branch_id = v_branch.id AND w.deleted_at IS NULL;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'Esta filial ainda não tem WhatsApp ligado.' USING ERRCODE = 'FA365', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
  END IF;
  IF v_phone IS NULL OR pg_catalog.length(v_name) > 120 THEN
    RAISE EXCEPTION 'O número de telefone é inválido.' USING ERRCODE = 'FA367', DETAIL = 'Destino da mensagem.';
  END IF;
  IF p_body IS NULL OR pg_catalog.length(pg_catalog.btrim(p_body)) NOT BETWEEN 1 AND 4096 THEN
    RAISE EXCEPTION 'A mensagem está vazia ou é longa demais.' USING ERRCODE = 'FA368', DETAIL = 'Texto da mensagem.';
  END IF;
  IF app.whatsapp_is_blocked(v_row.economic_group_id, v_phone) THEN
    RAISE EXCEPTION 'Este número pediu para não receber mensagens.' USING ERRCODE = 'FA366', DETAIL = 'Número na lista de quem não recebe.';
  END IF;
  INSERT INTO public.whatsapp_message (economic_group_id, branch_id, sender_branch_id, kind, requested_by, to_phone, to_name, body)
  VALUES (v_row.economic_group_id, v_branch.id, COALESCE(v_row.uses_branch_id, v_branch.id), 'test', app.current_user_id(), v_phone, v_name, pg_catalog.btrim(p_body))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Só a mensagem que ainda está na fila pode ser cancelada.
CREATE FUNCTION app.whatsapp_cancel(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.whatsapp_message;
BEGIN
  SELECT * INTO v_row FROM public.whatsapp_message m
   WHERE m.id = p_id AND m.economic_group_id = app.current_user_group() AND m.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('whatsapp_message %s.', p_id);
  END IF;
  IF NOT app.has_permission('whatsapp.manage', v_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('whatsapp.manage na filial %s.', v_row.branch_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'Só a mensagem que ainda está na fila pode ser cancelada.' USING ERRCODE = 'FA371', DETAIL = pg_catalog.format('Situação %s.', v_row.status);
  END IF;
  UPDATE public.whatsapp_message SET status = 'canceled', last_error = 'Cancelada na tela' WHERE id = v_row.id;
END;
$$;

-- As mensagens do período (as 2.000 mais recentes), das filiais que a pessoa administra. O telefone
-- do destino sai mascarado.
CREATE FUNCTION app.whatsapp_messages(p_from date, p_to date, p_branch_id uuid DEFAULT NULL, p_status text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_from date := COALESCE(p_from, app.routine_day(pg_catalog.now()));
  v_to date := COALESCE(p_to, app.routine_day(pg_catalog.now()));
BEGIN
  IF NOT app.has_permission_anywhere('whatsapp.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'whatsapp.manage.';
  END IF;
  IF v_to < v_from OR v_to - v_from > 366
     OR (p_status IS NOT NULL AND p_status NOT IN ('pending', 'sent', 'delivered', 'read', 'failed', 'canceled')) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros das mensagens do WhatsApp.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(x) ORDER BY x.created_at DESC)
      FROM (
        SELECT m.id, m.branch_id, b.name AS branch_name, sb.name AS sender_branch_name, m.kind, u.name AS requested_by,
               app.mask_phone(m.to_phone) AS to_phone, m.to_name, m.body, m.status, m.attempts, m.last_error,
               m.created_at, m.sent_at, m.delivered_at, m.read_at
          FROM public.whatsapp_message m
          JOIN public.branch b ON b.id = m.branch_id
          JOIN public.branch sb ON sb.id = m.sender_branch_id
          LEFT JOIN public.user_account u ON u.id = m.requested_by
         WHERE m.economic_group_id = app.current_user_group() AND m.deleted_at IS NULL
           AND app.has_permission('whatsapp.manage', m.branch_id)
           AND m.created_at >= (v_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
           AND m.created_at < ((v_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
           AND (p_branch_id IS NULL OR m.branch_id = p_branch_id)
           AND (p_status IS NULL OR m.status = p_status)
         ORDER BY m.created_at DESC LIMIT 2000
      ) x
  ), '[]'::jsonb);
END;
$$;

-- ===== Rotina da API (sem usuário, no contexto do WhatsApp) =====

CREATE FUNCTION app.require_whatsapp_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'whatsapp' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina do WhatsApp chamada fora dela.';
  END IF;
END;
$$;

-- O serviço do WhatsApp avisou a situação da conexão (open, connecting, close). Devolve se a conexão é nossa.
CREATE FUNCTION app.whatsapp_connection(p_instance text, p_state text, p_phone text DEFAULT NULL) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_status text := CASE p_state WHEN 'open' THEN 'connected' WHEN 'connecting' THEN 'connecting' WHEN 'close' THEN 'disconnected' END;
  v_phone text := NULLIF(pg_catalog.regexp_replace(pg_catalog.split_part(pg_catalog.split_part(COALESCE(p_phone, ''), '@', 1), ':', 1), '[^0-9]', '', 'g'), '');
BEGIN
  PERFORM app.require_whatsapp_worker();
  IF v_status IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação da conexão do WhatsApp.';
  END IF;
  UPDATE public.branch_whatsapp w
     SET status = v_status,
         status_at = CASE WHEN w.status = v_status THEN w.status_at ELSE pg_catalog.now() END,
         phone = CASE WHEN v_status = 'connected' AND v_phone ~ '^[0-9]{8,15}$' THEN v_phone ELSE w.phone END,
         -- Conectou de novo: recomeça sem pausa.
         consecutive_failures = CASE WHEN v_status = 'connected' AND w.status <> 'connected' THEN 0 ELSE w.consecutive_failures END,
         paused_until = CASE WHEN v_status = 'connected' AND w.status <> 'connected' THEN NULL ELSE w.paused_until END
   WHERE w.instance_name = p_instance AND w.deleted_at IS NULL AND w.uses_branch_id IS NULL;
  RETURN FOUND;
END;
$$;

-- As conexões que a rotina confere (para acertar a situação quando um aviso se perdeu).
CREATE FUNCTION app.whatsapp_instances() RETURNS TABLE (instance_name text, status text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_whatsapp_worker();
  RETURN QUERY SELECT w.instance_name, w.status FROM public.branch_whatsapp w
                WHERE w.deleted_at IS NULL AND w.uses_branch_id IS NULL AND (w.status <> 'disconnected' OR w.phone IS NOT NULL);
END;
$$;

-- As mensagens da vez: no máximo uma por número, só de número conectado, sem pausa, dentro do
-- horário, passado o intervalo desde a última tentativa e abaixo dos limites da hora e do dia.
CREATE FUNCTION app.whatsapp_claim(p_now timestamptz DEFAULT now())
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

-- Resultado de um envio:
--   sent: saiu (guarda a identificação para a confirmação de entrega);
--   invalid: o número não tem WhatsApp (não tenta de novo e não conta para a pausa);
--   disconnected: o número da filial caiu (a mensagem volta para a fila sem perder a tentativa);
--   retry: falhou (até 5 tentativas). Cinco falhas seguidas pausam o número por uma hora.
CREATE FUNCTION app.whatsapp_result(p_id uuid, p_outcome text, p_external_id text DEFAULT NULL, p_error text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.whatsapp_message;
  v_error text := pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_error, '')), ''), 300);
  v_status text;
BEGIN
  PERFORM app.require_whatsapp_worker();
  IF p_outcome NOT IN ('sent', 'invalid', 'disconnected', 'retry') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Resultado do envio do WhatsApp.';
  END IF;
  SELECT * INTO v_row FROM public.whatsapp_message m WHERE m.id = p_id AND m.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('whatsapp_message %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF p_outcome = 'sent' THEN
    UPDATE public.whatsapp_message SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL,
           external_id = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_external_id, '')), ''), 100)
     WHERE id = v_row.id;
    UPDATE public.branch_whatsapp SET consecutive_failures = 0 WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL;
    RETURN 'sent';
  END IF;
  IF p_outcome = 'invalid' THEN
    UPDATE public.whatsapp_message SET status = 'failed', last_error = COALESCE(v_error, 'O número não tem WhatsApp') WHERE id = v_row.id;
    RETURN 'failed';
  END IF;
  IF p_outcome = 'disconnected' THEN
    UPDATE public.whatsapp_message
       SET attempts = GREATEST(attempts - 1, 0), next_attempt_at = pg_catalog.now(), last_attempt_at = NULL,
           last_error = 'O número da filial está desconectado'
     WHERE id = v_row.id;
    UPDATE public.branch_whatsapp SET status = 'disconnected', status_at = pg_catalog.now()
     WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL AND status <> 'disconnected';
    RETURN 'pending';
  END IF;
  v_status := CASE WHEN v_row.attempts >= 5 THEN 'failed' ELSE 'pending' END;
  UPDATE public.whatsapp_message SET status = v_status, last_error = COALESCE(v_error, 'O envio falhou') WHERE id = v_row.id;
  UPDATE public.branch_whatsapp
     SET consecutive_failures = consecutive_failures + 1,
         paused_until = CASE WHEN consecutive_failures + 1 >= 5 THEN pg_catalog.now() + interval '1 hour' ELSE paused_until END
   WHERE branch_id = v_row.sender_branch_id AND deleted_at IS NULL;
  RETURN v_status;
END;
$$;

-- Confirmação que o WhatsApp manda depois: entregue, lida ou erro. Só anda para a frente.
CREATE FUNCTION app.whatsapp_delivery(p_instance text, p_external_id text, p_status text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_whatsapp_worker();
  IF p_status NOT IN ('delivered', 'read', 'error') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Confirmação do WhatsApp.';
  END IF;
  UPDATE public.whatsapp_message m
     SET status = CASE WHEN p_status = 'error' THEN 'failed' WHEN p_status = 'read' THEN 'read' ELSE 'delivered' END,
         delivered_at = CASE WHEN p_status = 'error' THEN m.delivered_at ELSE COALESCE(m.delivered_at, pg_catalog.now()) END,
         read_at = CASE WHEN p_status = 'read' THEN pg_catalog.now() ELSE m.read_at END,
         sent_at = CASE WHEN p_status = 'error' THEN NULL ELSE m.sent_at END,
         last_error = CASE WHEN p_status = 'error' THEN 'O WhatsApp não entregou a mensagem' ELSE m.last_error END
    FROM public.branch_whatsapp w
   WHERE w.instance_name = p_instance AND w.branch_id = m.sender_branch_id AND w.deleted_at IS NULL
     AND m.external_id = p_external_id AND m.deleted_at IS NULL
     AND ((p_status = 'delivered' AND m.status = 'sent')
       OR (p_status = 'read' AND m.status IN ('sent', 'delivered'))
       OR (p_status = 'error' AND m.status = 'sent'));
  RETURN FOUND;
END;
$$;

REVOKE ALL ON FUNCTION app.whatsapp_phone(text), app.mask_phone(text), app.whatsapp_row(public.branch), app.whatsapp_prepare(uuid),
  app.whatsapp_save(uuid, jsonb), app.whatsapp_resume(uuid), app.whatsapp_sent_since(uuid, timestamptz), app.whatsapp_branches(timestamptz),
  app.whatsapp_block(text, text), app.whatsapp_unblock(uuid), app.whatsapp_blocked(), app.whatsapp_is_blocked(uuid, text),
  app.whatsapp_enqueue(uuid, text, text, text), app.whatsapp_cancel(uuid), app.whatsapp_messages(date, date, uuid, text),
  app.require_whatsapp_worker(), app.whatsapp_connection(text, text, text), app.whatsapp_instances(), app.whatsapp_claim(timestamptz),
  app.whatsapp_result(uuid, text, text, text), app.whatsapp_delivery(text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.whatsapp_prepare(uuid), app.whatsapp_save(uuid, jsonb), app.whatsapp_resume(uuid), app.whatsapp_branches(timestamptz),
  app.whatsapp_block(text, text), app.whatsapp_unblock(uuid), app.whatsapp_blocked(), app.whatsapp_enqueue(uuid, text, text, text),
  app.whatsapp_cancel(uuid), app.whatsapp_messages(date, date, uuid, text), app.whatsapp_connection(text, text, text), app.whatsapp_instances(),
  app.whatsapp_claim(timestamptz), app.whatsapp_result(uuid, text, text, text), app.whatsapp_delivery(text, text, text) TO farmaerp_app;
