-- Up Migration

-- Chamadas de áudio e vídeo do suporte (Suri Equipe ↔ Plataforma).
--   A chamada é de um para um, entre a pessoa da conversa e o atendente que está com ela, e só existe
--   enquanto a conversa está em atendimento. Qualquer dos dois liga. Toca por 45 segundos; sem
--   resposta, fica como não atendida. O áudio e o vídeo vão direto de um aparelho para o outro e não
--   são gravados: aqui ficam só a situação da chamada e os recados de conexão que um lado deixa para
--   o outro (apagados quando a chamada termina). No fim, a chamada vira uma linha na conversa.
--   A chamada do suporte avisa o celular da pessoa mesmo com o app fechado.

CREATE TABLE support_call (
  -- O identificador vem de quem liga: repetir o pedido não abre outra chamada.
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  conversation_id uuid NOT NULL REFERENCES support_conversation (id),
  -- A pessoa da conversa e o atendente que estava com ela.
  user_id uuid NOT NULL REFERENCES user_account (id),
  agent_id uuid NOT NULL REFERENCES user_account (id),
  -- Quem ligou: o suporte (true) ou a pessoa (false).
  from_support boolean NOT NULL,
  kind text NOT NULL CONSTRAINT support_call_kind_check CHECK (kind IN ('audio', 'video')),
  status text NOT NULL DEFAULT 'ringing' CONSTRAINT support_call_status_check
    CHECK (status IN ('ringing', 'active', 'ended', 'declined', 'missed', 'canceled')),
  started_at timestamptz NOT NULL DEFAULT now(),
  answered_at timestamptz,
  ended_at timestamptz,
  -- Última vez que cada lado consultou a chamada: lado que some encerra a chamada.
  user_seen_at timestamptz NOT NULL DEFAULT now(),
  agent_seen_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT support_call_times_check CHECK (
    (status = 'ringing' AND answered_at IS NULL AND ended_at IS NULL)
    OR (status = 'active' AND answered_at IS NOT NULL AND ended_at IS NULL)
    OR (status = 'ended' AND answered_at IS NOT NULL AND ended_at IS NOT NULL)
    OR (status IN ('declined', 'missed', 'canceled') AND answered_at IS NULL AND ended_at IS NOT NULL)
  )
);
-- Uma chamada por vez em cada conversa.
CREATE UNIQUE INDEX support_call_open_key ON support_call (conversation_id) WHERE status IN ('ringing', 'active') AND deleted_at IS NULL;
CREATE INDEX support_call_conversation_idx ON support_call (conversation_id, started_at);
CREATE INDEX support_call_economic_group_id_idx ON support_call (economic_group_id);
CREATE INDEX support_call_user_id_idx ON support_call (user_id);
CREATE INDEX support_call_agent_id_idx ON support_call (agent_id) WHERE status IN ('ringing', 'active') AND deleted_at IS NULL;
CALL app.apply_table_standard('public.support_call');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON support_call
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'conversation_id', 'user_id', 'agent_id', 'from_support', 'kind', 'started_at', 'deleted_at'
  );
CREATE POLICY support_call_select ON support_call FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_support_call WITH (security_invoker = true) AS SELECT * FROM support_call WHERE deleted_at IS NULL;

CREATE SEQUENCE support_call_signal_seq;

-- Recados de conexão (oferta, resposta e caminhos de rede) que um lado deixa para o outro.
CREATE TABLE support_call_signal (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  call_id uuid NOT NULL REFERENCES support_call (id),
  seq bigint NOT NULL DEFAULT nextval('support_call_signal_seq'),
  from_support boolean NOT NULL,
  kind text NOT NULL CONSTRAINT support_call_signal_kind_check CHECK (kind IN ('offer', 'answer', 'candidate')),
  -- Esvaziado quando a chamada termina.
  payload text NOT NULL CONSTRAINT support_call_signal_payload_check CHECK (pg_catalog.length(payload) <= 20000),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX support_call_signal_seq_key ON support_call_signal (seq);
CREATE INDEX support_call_signal_call_idx ON support_call_signal (call_id, seq);
CREATE INDEX support_call_signal_economic_group_id_idx ON support_call_signal (economic_group_id);
CALL app.apply_table_standard('public.support_call_signal');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON support_call_signal
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'call_id', 'seq', 'from_support', 'kind', 'deleted_at');
CREATE POLICY support_call_signal_select ON support_call_signal FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_support_call_signal WITH (security_invoker = true) AS SELECT * FROM support_call_signal WHERE deleted_at IS NULL;

-- Aviso ao celular: a chamada do suporte entra nos tipos de aviso.
ALTER TABLE push_notification DROP CONSTRAINT push_notification_kind_check;
ALTER TABLE push_notification ADD CONSTRAINT push_notification_kind_check
  CHECK (kind IN ('support_message', 'release_request', 'support_call'));

CREATE OR REPLACE FUNCTION app.push_still_wanted(p_notification public.push_notification) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_notification.user_id AND u.deleted_at IS NULL AND u.is_active)
     AND CASE p_notification.kind
       WHEN 'support_message' THEN
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_message m JOIN public.support_conversation c ON c.id = m.conversation_id
            WHERE c.user_id = p_notification.user_id AND c.deleted_at IS NULL AND m.deleted_at IS NULL
              AND m.from_support AND m.seq > c.user_read_seq)
       WHEN 'support_call' THEN
         -- Só enquanto ainda toca.
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_call k
            WHERE k.id = p_notification.reference_id AND k.user_id = p_notification.user_id AND k.deleted_at IS NULL
              AND k.status = 'ringing' AND k.started_at > pg_catalog.now() - interval '45 seconds')
       ELSE EXISTS (
           SELECT 1 FROM public.release_request r
            WHERE r.id = p_notification.reference_id AND r.deleted_at IS NULL AND r.status = 'pending'
              AND r.expires_at > pg_catalog.now()
              AND app.user_has_permission(p_notification.user_id, r.permission_code, r.branch_id))
     END
$$;

CREATE FUNCTION app.support_call_json(k public.support_call) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', k.id, 'conversationId', k.conversation_id, 'kind', k.kind, 'status', k.status, 'fromSupport', k.from_support,
    'userName', (SELECT u.name FROM public.user_account u WHERE u.id = k.user_id),
    'agentName', (SELECT u.name FROM public.user_account u WHERE u.id = k.agent_id),
    'startedAt', k.started_at, 'answeredAt', k.answered_at, 'endedAt', k.ended_at)
$$;

-- Termina a chamada (com a conversa já segura por quem chama): guarda a situação, esvazia os recados
-- de conexão e deixa a linha da chamada na conversa, em nome de quem ligou.
CREATE FUNCTION app.support_call_finish(p_call public.support_call, p_status text) RETURNS public.support_call
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  finished public.support_call;
  stored public.support_message;
  label text;
  seconds integer;
BEGIN
  IF p_call.status NOT IN ('ringing', 'active') THEN
    RETURN p_call;
  END IF;
  UPDATE public.support_call k SET status = p_status, ended_at = pg_catalog.now() WHERE k.id = p_call.id RETURNING * INTO finished;
  UPDATE public.support_call_signal s SET payload = '' WHERE s.call_id = p_call.id AND s.payload <> '';

  label := CASE WHEN finished.kind = 'video' THEN '🎥 Chamada de vídeo' ELSE '📞 Chamada de áudio' END;
  IF finished.status = 'ended' THEN
    seconds := GREATEST(pg_catalog.floor(EXTRACT(EPOCH FROM finished.ended_at - finished.answered_at))::integer, 0);
    label := label || ' · ' || (seconds / 60)::text || ':' || pg_catalog.lpad((seconds % 60)::text, 2, '0');
  ELSIF finished.status = 'declined' THEN
    label := label || ' recusada';
  ELSE
    label := label || ' não atendida';
  END IF;
  INSERT INTO public.support_message (economic_group_id, conversation_id, seq, from_support, author_id, author_name, kind, body)
  SELECT finished.economic_group_id, finished.conversation_id, pg_catalog.nextval('public.support_message_seq'),
         finished.from_support, u.id, u.name, 'text', label
    FROM public.user_account u WHERE u.id = CASE WHEN finished.from_support THEN finished.agent_id ELSE finished.user_id END
  RETURNING * INTO stored;
  UPDATE public.support_conversation c
     SET last_seq = stored.seq, last_message_at = stored.sent_at,
         support_read_seq = CASE WHEN finished.from_support THEN stored.seq ELSE c.support_read_seq END,
         user_received_seq = CASE WHEN finished.from_support THEN c.user_received_seq ELSE stored.seq END,
         user_read_seq = CASE WHEN finished.from_support THEN c.user_read_seq ELSE stored.seq END
   WHERE c.id = finished.conversation_id;
  RETURN finished;
END;
$$;

-- Segura a conversa e a chamada (sempre nesta ordem) e encerra o que já passou do tempo: tocou 45
-- segundos sem resposta, um dos lados sumiu por 30 segundos, ou a conversa saiu do atendente.
CREATE FUNCTION app.support_call_locked(p_call_id uuid) RETURNS public.support_call
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  call public.support_call;
  conversation public.support_conversation;
BEGIN
  SELECT k.* INTO call FROM public.support_call k WHERE k.id = p_call_id AND k.deleted_at IS NULL;
  IF call.id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT c.* INTO conversation FROM public.support_conversation c WHERE c.id = call.conversation_id FOR UPDATE;
  SELECT k.* INTO call FROM public.support_call k WHERE k.id = p_call_id FOR UPDATE;
  IF call.status = 'ringing' AND (
       call.started_at < pg_catalog.now() - interval '45 seconds'
       OR conversation.status <> 'attending' OR conversation.assigned_to IS DISTINCT FROM call.agent_id) THEN
    RETURN app.support_call_finish(call, 'missed');
  END IF;
  IF call.status = 'active' AND (
       LEAST(call.user_seen_at, call.agent_seen_at) < pg_catalog.now() - interval '30 seconds'
       OR conversation.status <> 'attending' OR conversation.assigned_to IS DISTINCT FROM call.agent_id) THEN
    RETURN app.support_call_finish(call, 'ended');
  END IF;
  RETURN call;
END;
$$;

-- A chamada, para um dos dois lados dela: a pessoa (pelo app) ou o atendente (pela Plataforma).
-- Com p_present, marca que este lado está na chamada (a tela dela aberta e consultando).
CREATE FUNCTION app.support_call_for(p_call_id uuid, p_platform boolean, p_present boolean) RETURNS public.support_call
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  call public.support_call;
BEGIN
  IF COALESCE(p_platform, false) THEN
    PERFORM app.require_platform_admin();
  ELSE
    PERFORM app.require_support_chat();
  END IF;
  call := app.support_call_locked(p_call_id);
  IF call.id IS NULL OR app.current_user_id() IS DISTINCT FROM (CASE WHEN COALESCE(p_platform, false) THEN call.agent_id ELSE call.user_id END) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('support_call %s.', p_call_id);
  END IF;
  -- A presença é anotada no máximo a cada 5 segundos, para a consulta de segundo em segundo não regravar a linha.
  IF p_present AND call.status IN ('ringing', 'active') THEN
    IF COALESCE(p_platform, false) AND call.agent_seen_at < pg_catalog.now() - interval '5 seconds' THEN
      UPDATE public.support_call k SET agent_seen_at = pg_catalog.now() WHERE k.id = call.id RETURNING * INTO call;
    ELSIF NOT COALESCE(p_platform, false) AND call.user_seen_at < pg_catalog.now() - interval '5 seconds' THEN
      UPDATE public.support_call k SET user_seen_at = pg_catalog.now() WHERE k.id = call.id RETURNING * INTO call;
    END IF;
  END IF;
  RETURN call;
END;
$$;

-- Liga. Sem conversa informada, é a pessoa ligando para quem a atende; com conversa, é o atendente.
CREATE FUNCTION app.start_support_call(p_id uuid, p_conversation_id uuid, p_kind text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
  existing public.support_call;
  open_call public.support_call;
  call public.support_call;
  from_support boolean := p_conversation_id IS NOT NULL;
BEGIN
  IF from_support THEN
    conversation := app.support_conversation_for_update(p_conversation_id);
  ELSE
    PERFORM app.require_support_chat();
    SELECT c.* INTO conversation FROM public.support_conversation c
     WHERE c.user_id = app.current_user_id() AND c.deleted_at IS NULL FOR UPDATE;
  END IF;
  IF p_id IS NULL OR p_kind IS NULL OR p_kind NOT IN ('audio', 'video') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Chamada do suporte.';
  END IF;
  IF conversation.id IS NULL OR conversation.status <> 'attending'
     OR (from_support AND conversation.assigned_to <> app.current_user_id()) THEN
    RAISE EXCEPTION 'A chamada só pode ser feita enquanto um atendente está na conversa.' USING ERRCODE = 'FA246';
  END IF;
  -- Pedido repetido (rede ruim): devolve a mesma chamada.
  SELECT k.* INTO existing FROM public.support_call k WHERE k.id = p_id;
  IF existing.id IS NOT NULL THEN
    IF existing.conversation_id <> conversation.id OR existing.from_support <> from_support THEN
      RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Chamada do suporte repetida.';
    END IF;
    RETURN app.support_call_json(app.support_call_locked(existing.id));
  END IF;
  SELECT k.* INTO open_call FROM public.support_call k
   WHERE k.conversation_id = conversation.id AND k.status IN ('ringing', 'active') AND k.deleted_at IS NULL;
  IF open_call.id IS NOT NULL THEN
    open_call := app.support_call_locked(open_call.id);
    IF open_call.status IN ('ringing', 'active') THEN
      RAISE EXCEPTION 'Já existe uma chamada em andamento nesta conversa.' USING ERRCODE = 'FA247';
    END IF;
  END IF;
  INSERT INTO public.support_call (id, economic_group_id, conversation_id, user_id, agent_id, from_support, kind)
  VALUES (p_id, conversation.economic_group_id, conversation.id, conversation.user_id, conversation.assigned_to, from_support, p_kind)
  RETURNING * INTO call;
  IF from_support THEN
    PERFORM app.queue_push(call.economic_group_id, call.user_id, 'support_call', call.id);
  END IF;
  RETURN app.support_call_json(call);
END;
$$;

-- A chamada tocando ou em andamento para quem consulta (nulo: nenhuma). É por aqui que o outro lado
-- fica sabendo que está sendo chamado. Não conta como presença: chamada sem ninguém na tela dela
-- (app fechado no meio, página recarregada) termina sozinha em 30 segundos.
CREATE FUNCTION app.support_call_current(p_platform boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found uuid;
  call public.support_call;
BEGIN
  IF COALESCE(p_platform, false) THEN
    PERFORM app.require_platform_admin();
    SELECT k.id INTO found FROM public.support_call k
     WHERE k.agent_id = app.current_user_id() AND k.status IN ('ringing', 'active') AND k.deleted_at IS NULL
     ORDER BY k.started_at DESC LIMIT 1;
  ELSE
    PERFORM app.require_support_chat();
    SELECT k.id INTO found FROM public.support_call k
     WHERE k.user_id = app.current_user_id() AND k.status IN ('ringing', 'active') AND k.deleted_at IS NULL
     ORDER BY k.started_at DESC LIMIT 1;
  END IF;
  IF found IS NULL THEN
    RETURN NULL;
  END IF;
  call := app.support_call_for(found, p_platform, false);
  RETURN CASE WHEN call.status IN ('ringing', 'active') THEN app.support_call_json(call) END;
END;
$$;

-- A situação da chamada e os recados de conexão que o outro lado deixou depois da posição dada.
CREATE FUNCTION app.support_call_state(p_call_id uuid, p_platform boolean, p_after bigint) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  call public.support_call := app.support_call_for(p_call_id, p_platform, true);
BEGIN
  RETURN pg_catalog.jsonb_build_object(
    'call', app.support_call_json(call),
    'signals', (
      SELECT COALESCE(pg_catalog.jsonb_agg(
               pg_catalog.jsonb_build_object('seq', s.seq, 'kind', s.kind, 'payload', s.payload) ORDER BY s.seq), '[]'::jsonb)
        FROM public.support_call_signal s
       WHERE s.call_id = call.id AND s.deleted_at IS NULL AND s.payload <> ''
         AND s.from_support <> COALESCE(p_platform, false) AND s.seq > COALESCE(p_after, 0)));
END;
$$;

-- Quem foi chamado atende ou recusa.
CREATE FUNCTION app.answer_support_call(p_call_id uuid, p_platform boolean, p_accept boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  call public.support_call := app.support_call_for(p_call_id, p_platform, true);
BEGIN
  -- Quem ligou não atende a própria chamada.
  IF call.from_support = COALESCE(p_platform, false) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Atender a própria chamada.';
  END IF;
  IF call.status <> 'ringing' THEN
    RAISE EXCEPTION 'A chamada já foi encerrada.' USING ERRCODE = 'FA248';
  END IF;
  IF COALESCE(p_accept, false) THEN
    UPDATE public.support_call k
       SET status = 'active', answered_at = pg_catalog.now(), user_seen_at = pg_catalog.now(), agent_seen_at = pg_catalog.now()
     WHERE k.id = call.id RETURNING * INTO call;
  ELSE
    call := app.support_call_finish(call, 'declined');
  END IF;
  RETURN app.support_call_json(call);
END;
$$;

-- Um lado deixa um recado de conexão para o outro. Só com a chamada atendida.
CREATE FUNCTION app.send_support_call_signal(p_call_id uuid, p_platform boolean, p_kind text, p_payload text) RETURNS bigint
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  call public.support_call := app.support_call_for(p_call_id, p_platform, true);
  stored bigint;
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('offer', 'answer', 'candidate')
     OR COALESCE(p_payload, '') = '' OR pg_catalog.length(p_payload) > 20000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Recado de conexão da chamada.';
  END IF;
  IF call.status <> 'active' THEN
    RAISE EXCEPTION 'A chamada já foi encerrada.' USING ERRCODE = 'FA248';
  END IF;
  -- Limite por chamada: uma conexão normal usa poucas dezenas de recados.
  IF (SELECT pg_catalog.count(*) FROM public.support_call_signal s WHERE s.call_id = call.id) >= 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Recados de conexão demais na chamada.';
  END IF;
  INSERT INTO public.support_call_signal (economic_group_id, call_id, from_support, kind, payload)
  VALUES (call.economic_group_id, call.id, COALESCE(p_platform, false), p_kind, p_payload)
  RETURNING seq INTO stored;
  RETURN stored;
END;
$$;

-- Desliga. Tocando: quem ligou cancela, quem foi chamado recusa. Já terminada: devolve como está.
CREATE FUNCTION app.end_support_call(p_call_id uuid, p_platform boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  call public.support_call := app.support_call_for(p_call_id, p_platform, true);
BEGIN
  IF call.status = 'ringing' THEN
    call := app.support_call_finish(call, CASE WHEN call.from_support = COALESCE(p_platform, false) THEN 'canceled' ELSE 'declined' END);
  ELSIF call.status = 'active' THEN
    call := app.support_call_finish(call, 'ended');
  END IF;
  RETURN app.support_call_json(call);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.start_support_call(uuid, uuid, text), app.support_call_current(boolean), app.support_call_state(uuid, boolean, bigint),
  app.answer_support_call(uuid, boolean, boolean), app.send_support_call_signal(uuid, boolean, text, text),
  app.end_support_call(uuid, boolean)
  TO farmaerp_app;
