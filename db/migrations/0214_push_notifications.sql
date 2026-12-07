-- Up Migration

-- Aviso com o app fechado (Suri Equipe).
--   O celular registra o endereço de aviso dele (o do serviço de mensagens do Android) preso à sessão
--   de quem entrou: saiu, a sessão venceu ou foi revogada, o aparelho não recebe mais.
--   Os avisos nascem aqui, por gatilho: mensagem nova do suporte avisa a pessoa da conversa; pedido de
--   liberação do PDV avisa quem pode responder naquela filial. Vão para uma fila, e a rotina da API
--   os envia. O aviso leva só o tipo ("mensagem do suporte", "pedido de liberação"): nunca o conteúdo.
--   Quem recebe é conferido de novo na hora do envio (permissão, pessoa ativa, mensagem ainda não
--   lida, pedido ainda aguardando).

CREATE TABLE push_device (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  session_id uuid NOT NULL REFERENCES user_session (id),
  token text NOT NULL CONSTRAINT push_device_token_check CHECK (pg_catalog.length(token) BETWEEN 20 AND 4096),
  -- Saiu do app, outro usuário entrou no mesmo aparelho ou o serviço de mensagens recusou o endereço.
  disabled_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
-- Um endereço vale para um aparelho e uma sessão por vez.
CREATE UNIQUE INDEX push_device_token_key ON push_device (token) WHERE disabled_at IS NULL AND deleted_at IS NULL;
CREATE INDEX push_device_user_idx ON push_device (user_id) WHERE disabled_at IS NULL AND deleted_at IS NULL;
CREATE INDEX push_device_economic_group_id_idx ON push_device (economic_group_id);
CREATE INDEX push_device_session_id_idx ON push_device (session_id);
CALL app.apply_table_standard('public.push_device');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON push_device
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'session_id', 'token', 'deleted_at');
CREATE POLICY push_device_select ON push_device FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_push_device WITH (security_invoker = true) AS SELECT * FROM push_device WHERE deleted_at IS NULL;

CREATE TABLE push_notification (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  kind text NOT NULL CONSTRAINT push_notification_kind_check CHECK (kind IN ('support_message', 'release_request')),
  -- A mensagem do suporte ou o pedido de liberação que gerou o aviso.
  reference_id uuid NOT NULL,
  status text NOT NULL DEFAULT 'pending' CONSTRAINT push_notification_status_check CHECK (status IN ('pending', 'sent', 'skipped', 'failed')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT push_notification_attempts_check CHECK (attempts >= 0),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT push_notification_finished_check CHECK ((status = 'pending') = (finished_at IS NULL))
);
-- Um aviso por vez de cada tipo para a pessoa: várias mensagens seguidas viram um aviso só.
CREATE UNIQUE INDEX push_notification_pending_key ON push_notification (user_id, kind) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX push_notification_due_idx ON push_notification (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX push_notification_economic_group_id_idx ON push_notification (economic_group_id);
CREATE INDEX push_notification_user_id_idx ON push_notification (user_id);
CALL app.apply_table_standard('public.push_notification');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON push_notification
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'kind', 'reference_id', 'deleted_at');
CREATE POLICY push_notification_select ON push_notification FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_push_notification WITH (security_invoker = true) AS SELECT * FROM push_notification WHERE deleted_at IS NULL;

-- Aparelhos da pessoa que ainda podem receber: endereço ativo e sessão do app valendo.
CREATE FUNCTION app.push_devices_of(p_user_id uuid) RETURNS SETOF public.push_device
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT d.* FROM public.push_device d
    JOIN public.user_session s ON s.id = d.session_id
   WHERE d.user_id = p_user_id AND d.disabled_at IS NULL AND d.deleted_at IS NULL
     AND s.revoked_at IS NULL AND s.deleted_at IS NULL
     AND CASE WHEN s.long_lived THEN s.last_seen_at > pg_catalog.now() - interval '30 days'
              ELSE s.last_seen_at > pg_catalog.now() - interval '8 hours' AND s.created_at > pg_catalog.now() - interval '12 hours' END
$$;

-- O app informa o endereço de aviso do aparelho, preso à sessão atual. Repetir não muda nada; o
-- mesmo aparelho com outra pessoa (ou outra sessão) passa a valer só para a nova.
CREATE FUNCTION app.register_push_device(p_token_hash text, p_token text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  session public.user_session;
BEGIN
  SELECT s.* INTO session FROM public.user_session s
   WHERE s.token_hash = p_token_hash AND s.user_id = app.current_user_id() AND s.revoked_at IS NULL AND s.deleted_at IS NULL;
  IF session.id IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Endereço de aviso sem sessão.';
  END IF;
  IF p_token IS NULL OR pg_catalog.length(p_token) NOT BETWEEN 20 AND 4096 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Endereço de aviso do aparelho.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.push_device d
              WHERE d.token = p_token AND d.session_id = session.id AND d.disabled_at IS NULL AND d.deleted_at IS NULL) THEN
    RETURN;
  END IF;
  UPDATE public.push_device d SET disabled_at = pg_catalog.now()
   WHERE d.disabled_at IS NULL AND d.deleted_at IS NULL AND (d.token = p_token OR d.session_id = session.id);
  INSERT INTO public.push_device (economic_group_id, user_id, session_id, token)
  SELECT u.economic_group_id, u.id, session.id, p_token FROM public.user_account u WHERE u.id = session.user_id;
END;
$$;

-- Ao sair do app: o aparelho para de receber.
CREATE FUNCTION app.unregister_push_device(p_token_hash text) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  UPDATE public.push_device d SET disabled_at = pg_catalog.now()
    FROM public.user_session s
   WHERE s.id = d.session_id AND s.token_hash = p_token_hash AND s.user_id = app.current_user_id()
     AND d.disabled_at IS NULL AND d.deleted_at IS NULL
$$;

-- Põe o aviso na fila. Já havendo um do mesmo tipo esperando para a pessoa, fica só aquele.
CREATE FUNCTION app.queue_push(p_group_id uuid, p_user_id uuid, p_kind text, p_reference_id uuid) RETURNS void
LANGUAGE sql
SET search_path = ''
AS $$
  INSERT INTO public.push_notification (economic_group_id, user_id, kind, reference_id)
  SELECT p_group_id, p_user_id, p_kind, p_reference_id
   WHERE EXISTS (SELECT 1 FROM app.push_devices_of(p_user_id))
  ON CONFLICT (user_id, kind) WHERE status = 'pending' AND deleted_at IS NULL DO NOTHING
$$;

-- Mensagem do suporte: avisa a pessoa da conversa.
CREATE FUNCTION app.support_message_push() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.from_support THEN
    PERFORM app.queue_push(c.economic_group_id, c.user_id, 'support_message', NEW.id)
       FROM public.support_conversation c WHERE c.id = NEW.conversation_id;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER support_message_push AFTER INSERT ON support_message
  FOR EACH ROW EXECUTE FUNCTION app.support_message_push();

-- Pedido de liberação: avisa quem pode responder naquela filial (menos quem pediu).
CREATE FUNCTION app.release_request_push() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'pending' THEN
    PERFORM app.queue_push(NEW.economic_group_id, u.id, 'release_request', NEW.id)
       FROM public.user_account u
      WHERE u.economic_group_id = NEW.economic_group_id AND u.deleted_at IS NULL AND u.is_active
        AND u.id <> NEW.requested_by
        AND EXISTS (SELECT 1 FROM app.push_devices_of(u.id))
        AND app.user_has_permission(u.id, NEW.permission_code, NEW.branch_id);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER release_request_push AFTER INSERT ON release_request
  FOR EACH ROW EXECUTE FUNCTION app.release_request_push();

CREATE FUNCTION app.require_push_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'push' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Rotina dos avisos.';
  END IF;
END;
$$;

-- O aviso ainda faz sentido: pessoa ativa, com a permissão, e o assunto ainda pendente (mensagem do
-- suporte que a pessoa não leu; pedido de liberação aguardando resposta).
CREATE FUNCTION app.push_still_wanted(p_notification public.push_notification) RETURNS boolean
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
       ELSE EXISTS (
           SELECT 1 FROM public.release_request r
            WHERE r.id = p_notification.reference_id AND r.deleted_at IS NULL AND r.status = 'pending'
              AND r.expires_at > pg_catalog.now()
              AND app.user_has_permission(p_notification.user_id, r.permission_code, r.branch_id))
     END
$$;

-- A rotina pega os avisos da vez, com os endereços dos aparelhos de cada pessoa. O que não faz
-- mais sentido (já leu, já respondeu, saiu do app) é dispensado aqui mesmo. Cada aviso pego só
-- volta a ser oferecido depois de 2 minutos, para duas rotinas não enviarem o mesmo.
CREATE FUNCTION app.claim_push_notifications(p_limit integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.push_notification;
  devices jsonb;
  result jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_push_worker();
  FOR item IN
    SELECT n.* FROM public.push_notification n
     WHERE n.status = 'pending' AND n.deleted_at IS NULL AND n.next_attempt_at <= pg_catalog.now()
     ORDER BY n.next_attempt_at LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
       FOR UPDATE SKIP LOCKED
  LOOP
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', d.id, 'token', d.token)), '[]'::jsonb)
      INTO devices FROM app.push_devices_of(item.user_id) d;
    IF devices = '[]'::jsonb OR NOT app.push_still_wanted(item) THEN
      UPDATE public.push_notification n SET status = 'skipped', finished_at = pg_catalog.now() WHERE n.id = item.id;
    ELSE
      UPDATE public.push_notification n
         SET attempts = n.attempts + 1, next_attempt_at = pg_catalog.now() + interval '2 minutes'
       WHERE n.id = item.id;
      result := result || pg_catalog.jsonb_build_object('id', item.id, 'kind', item.kind, 'devices', devices);
    END IF;
  END LOOP;
  RETURN result;
END;
$$;

-- Resultado do envio: entregue ao serviço de mensagens (sent), tentar depois (retry) ou sem aparelho
-- que receba (nenhum dos dois). Endereços que o serviço recusou saem de uso. Depois de 5 tentativas
-- o aviso é dado como falho.
CREATE FUNCTION app.finish_push_notification(p_id uuid, p_sent boolean, p_retry boolean, p_invalid_devices uuid[]) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_push_worker();
  UPDATE public.push_device d SET disabled_at = pg_catalog.now()
   WHERE d.id = ANY (COALESCE(p_invalid_devices, '{}')) AND d.disabled_at IS NULL;
  UPDATE public.push_notification n
     SET status = CASE WHEN p_sent THEN 'sent' WHEN p_retry AND n.attempts < 5 THEN 'pending' WHEN p_retry THEN 'failed' ELSE 'skipped' END,
         finished_at = CASE WHEN NOT p_sent AND p_retry AND n.attempts < 5 THEN NULL ELSE pg_catalog.now() END
   WHERE n.id = p_id AND n.status = 'pending';
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.register_push_device(text, text), app.unregister_push_device(text),
  app.claim_push_notifications(integer), app.finish_push_notification(uuid, boolean, boolean, uuid[])
  TO farmaerp_app;
