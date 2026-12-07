-- Up Migration

-- Chat de suporte (Suri Equipe ↔ Plataforma).
--   Quem tem a permissão support.chat conversa com o suporte pelo app: texto, emoji, imagem, áudio
--   e vídeo. Cada pessoa tem uma conversa só. Do outro lado, só os administradores da plataforma
--   atendem, por fila: a conversa espera (a mais antiga primeiro), um atendente a pega, responde,
--   devolve à fila ou encerra. Mensagem nova numa conversa encerrada a reabre na fila.
--   As mensagens são imutáveis. O arquivo do anexo fica em disco, na API; aqui ficam só o tipo, o
--   tamanho e o resumo. Depois de 10 dias o arquivo sai do disco e a mensagem fica como "expirado".
--   Ninguém lê as tabelas direto: tudo passa pelas funções, que conferem quem é quem.

INSERT INTO permission (code, module, name) VALUES
  ('support.chat', 'Suporte', 'Conversar com o suporte pelo Suri Equipe');

CREATE TABLE support_conversation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  status text NOT NULL DEFAULT 'waiting' CONSTRAINT support_conversation_status_check CHECK (status IN ('waiting', 'attending', 'closed')),
  -- Atendente atual (em atendimento) ou o último que atendeu (encerrada).
  assigned_to uuid REFERENCES user_account (id),
  waiting_since timestamptz NOT NULL DEFAULT now(),
  -- Posição da última mensagem e até onde cada lado recebeu e leu.
  last_seq bigint NOT NULL DEFAULT 0,
  last_message_at timestamptz NOT NULL DEFAULT now(),
  user_received_seq bigint NOT NULL DEFAULT 0,
  user_read_seq bigint NOT NULL DEFAULT 0,
  support_read_seq bigint NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT support_conversation_attending_check CHECK (status <> 'attending' OR assigned_to IS NOT NULL)
);
-- Uma conversa por pessoa.
CREATE UNIQUE INDEX support_conversation_user_key ON support_conversation (user_id) WHERE deleted_at IS NULL;
CREATE INDEX support_conversation_economic_group_id_idx ON support_conversation (economic_group_id);
CREATE INDEX support_conversation_assigned_to_idx ON support_conversation (assigned_to);
CREATE INDEX support_conversation_queue_idx ON support_conversation (status, waiting_since) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.support_conversation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON support_conversation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'deleted_at');
CREATE POLICY support_conversation_select ON support_conversation FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_support_conversation WITH (security_invoker = true) AS SELECT * FROM support_conversation WHERE deleted_at IS NULL;

-- A ordem das mensagens é a desta sequência; quem grava segura a conversa, então dentro de uma
-- conversa a ordem é a de gravação e a consulta "depois da posição N" não perde nenhuma.
CREATE SEQUENCE support_message_seq;

CREATE TABLE support_message (
  -- O identificador vem de quem envia (app ou retaguarda): repetir o envio não duplica.
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  conversation_id uuid NOT NULL REFERENCES support_conversation (id),
  seq bigint NOT NULL,
  from_support boolean NOT NULL,
  author_id uuid NOT NULL REFERENCES user_account (id),
  author_name text NOT NULL,
  kind text NOT NULL CONSTRAINT support_message_kind_check CHECK (kind IN ('text', 'image', 'audio', 'video')),
  body text NOT NULL DEFAULT '' CONSTRAINT support_message_body_check CHECK (pg_catalog.length(body) <= 4000),
  file_mime text,
  file_size bigint,
  file_sha256 text,
  duration_seconds integer,
  -- Quando o arquivo saiu do disco (guarda de 10 dias).
  file_removed_at timestamptz,
  sent_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT support_message_content_check CHECK (
    (kind = 'text' AND pg_catalog.btrim(body) <> '' AND file_mime IS NULL AND file_size IS NULL AND file_sha256 IS NULL AND duration_seconds IS NULL)
    OR (kind <> 'text' AND file_mime IS NOT NULL AND file_size > 0 AND file_sha256 ~ '^[0-9a-f]{64}$')
  )
);
CREATE UNIQUE INDEX support_message_seq_key ON support_message (seq);
CREATE INDEX support_message_conversation_idx ON support_message (conversation_id, seq);
CREATE INDEX support_message_economic_group_id_idx ON support_message (economic_group_id);
CREATE INDEX support_message_author_id_idx ON support_message (author_id);
CREATE INDEX support_message_file_idx ON support_message (sent_at) WHERE kind <> 'text' AND file_removed_at IS NULL AND deleted_at IS NULL;
CALL app.apply_table_standard('public.support_message');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON support_message
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'conversation_id', 'seq', 'from_support', 'author_id', 'author_name', 'kind', 'body',
    'file_mime', 'file_size', 'file_sha256', 'duration_seconds', 'sent_at', 'deleted_at'
  );
CREATE POLICY support_message_select ON support_message FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_support_message WITH (security_invoker = true) AS SELECT * FROM support_message WHERE deleted_at IS NULL;

-- Quem abriu, pegou, devolveu, encerrou ou reabriu a conversa, e quando.
CREATE TABLE support_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  conversation_id uuid NOT NULL REFERENCES support_conversation (id),
  event text NOT NULL CONSTRAINT support_event_event_check CHECK (event IN ('opened', 'taken', 'released', 'closed', 'reopened')),
  actor_id uuid NOT NULL REFERENCES user_account (id),
  actor_name text NOT NULL,
  -- Posição da última mensagem na hora: o evento aparece depois dela na conversa.
  after_seq bigint NOT NULL,
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX support_event_conversation_idx ON support_event (conversation_id, occurred_at);
CREATE INDEX support_event_economic_group_id_idx ON support_event (economic_group_id);
CREATE INDEX support_event_actor_id_idx ON support_event (actor_id);
CALL app.apply_table_standard('public.support_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON support_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'conversation_id', 'event', 'actor_id', 'actor_name', 'after_seq', 'occurred_at', 'deleted_at'
  );
CREATE POLICY support_event_select ON support_event FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_support_event WITH (security_invoker = true) AS SELECT * FROM support_event WHERE deleted_at IS NULL;

-- Tamanho máximo do anexo, em bytes, pelo tipo; NULL quando o tipo de arquivo não é aceito.
CREATE FUNCTION app.support_attachment_limit(p_kind text, p_mime text) RETURNS bigint
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_kind = 'image' AND p_mime IN ('image/jpeg', 'image/png', 'image/webp') THEN 10 * 1024 * 1024
    WHEN p_kind = 'audio' AND p_mime IN ('audio/mp4', 'audio/aac', 'audio/mpeg', 'audio/ogg', 'audio/webm') THEN 10 * 1024 * 1024
    WHEN p_kind = 'video' AND p_mime IN ('video/mp4', 'video/webm', 'video/3gpp', 'video/quicktime') THEN 50 * 1024 * 1024
  END::bigint
$$;

-- Confere o conteúdo de uma mensagem antes de gravar (e o anexo antes de a API ler o arquivo).
CREATE FUNCTION app.support_validate_content(
  p_kind text, p_body text, p_mime text, p_size bigint, p_duration integer
) RETURNS void
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
  IF p_kind IS NULL OR p_kind NOT IN ('text', 'image', 'audio', 'video') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tipo de mensagem do suporte.';
  END IF;
  IF pg_catalog.length(COALESCE(p_body, '')) > 4000 OR (p_kind = 'text' AND pg_catalog.btrim(COALESCE(p_body, '')) = '') THEN
    RAISE EXCEPTION 'A mensagem está vazia ou passou de 4.000 caracteres.' USING ERRCODE = 'FA593';
  END IF;
  IF p_kind = 'text' THEN
    RETURN;
  END IF;
  IF app.support_attachment_limit(p_kind, p_mime) IS NULL THEN
    RAISE EXCEPTION 'Este tipo de arquivo não é aceito no suporte.' USING ERRCODE = 'FA594';
  END IF;
  IF p_size IS NULL OR p_size < 1 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Anexo do suporte vazio.';
  END IF;
  IF p_size > app.support_attachment_limit(p_kind, p_mime) OR (p_kind = 'audio' AND COALESCE(p_duration, 0) > 300) THEN
    RAISE EXCEPTION 'O arquivo é grande demais para o suporte.' USING ERRCODE = 'FA595';
  END IF;
  IF p_duration IS NOT NULL AND p_duration NOT BETWEEN 0 AND 3600 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Duração do anexo do suporte.';
  END IF;
END;
$$;

CREATE FUNCTION app.require_support_chat() RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NULL OR NOT app.has_permission_anywhere('support.chat') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Suporte sem support.chat.';
  END IF;
END;
$$;

CREATE FUNCTION app.support_message_json(m public.support_message) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', m.id, 'seq', m.seq, 'fromSupport', m.from_support, 'authorName', m.author_name,
    'kind', m.kind, 'body', m.body, 'sentAt', m.sent_at,
    'file', CASE WHEN m.kind <> 'text' THEN pg_catalog.jsonb_build_object(
      'mime', m.file_mime, 'size', m.file_size, 'durationSeconds', m.duration_seconds,
      'expired', m.file_removed_at IS NOT NULL) END)
$$;

-- Mensagens de uma conversa depois da posição dada; sem posição, as 200 mais recentes.
CREATE FUNCTION app.support_messages_after(p_conversation_id uuid, p_after bigint) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(app.support_message_json(m) ORDER BY m.seq), '[]'::jsonb)
    FROM (
      SELECT * FROM public.support_message x
       WHERE x.conversation_id = p_conversation_id AND x.deleted_at IS NULL AND x.seq > COALESCE(p_after, 0)
       ORDER BY x.seq DESC LIMIT 200
    ) m
$$;

-- Grava a mensagem com a conversa já segura por quem chama. Repetir o mesmo envio devolve a mesma mensagem.
CREATE FUNCTION app.support_store_message(
  p_conversation public.support_conversation, p_id uuid, p_from_support boolean,
  p_kind text, p_body text, p_mime text, p_size bigint, p_sha256 text, p_duration integer
) RETURNS public.support_message
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  existing public.support_message;
  stored public.support_message;
BEGIN
  SELECT m.* INTO existing FROM public.support_message m WHERE m.id = p_id;
  IF existing.id IS NOT NULL THEN
    IF existing.conversation_id <> p_conversation.id OR existing.author_id <> app.current_user_id() THEN
      RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Mensagem do suporte repetida.';
    END IF;
    RETURN existing;
  END IF;
  PERFORM app.support_validate_content(p_kind, p_body, p_mime, p_size, p_duration);
  IF p_kind <> 'text' AND COALESCE(p_sha256, '') !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Resumo do anexo do suporte.';
  END IF;
  INSERT INTO public.support_message (
    id, economic_group_id, conversation_id, seq, from_support, author_id, author_name,
    kind, body, file_mime, file_size, file_sha256, duration_seconds)
  SELECT p_id, p_conversation.economic_group_id, p_conversation.id, pg_catalog.nextval('public.support_message_seq'),
         p_from_support, u.id, u.name, p_kind, pg_catalog.btrim(COALESCE(p_body, '')),
         CASE WHEN p_kind <> 'text' THEN p_mime END, CASE WHEN p_kind <> 'text' THEN p_size END,
         CASE WHEN p_kind <> 'text' THEN p_sha256 END, CASE WHEN p_kind <> 'text' THEN p_duration END
    FROM public.user_account u WHERE u.id = app.current_user_id()
  RETURNING * INTO stored;
  RETURN stored;
END;
$$;

-- A posição do evento é a da última mensagem da conversa como quem chama a tem em mãos.
CREATE FUNCTION app.support_log_event(p_conversation public.support_conversation, p_event text) RETURNS void
LANGUAGE sql
SET search_path = ''
AS $$
  INSERT INTO public.support_event (economic_group_id, conversation_id, event, actor_id, actor_name, after_seq)
  SELECT p_conversation.economic_group_id, p_conversation.id, p_event, u.id, u.name,
         p_conversation.last_seq
    FROM public.user_account u WHERE u.id = app.current_user_id()
$$;

-- ---------------------------------------------------------------------------------------------
-- Lado do funcionário (Suri Equipe)
-- ---------------------------------------------------------------------------------------------

-- Mensagens do suporte que a pessoa ainda não leu (selo do atalho). Conta como "entregue".
CREATE FUNCTION app.support_chat_unread() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
BEGIN
  PERFORM app.require_support_chat();
  SELECT c.* INTO conversation FROM public.support_conversation c
   WHERE c.user_id = app.current_user_id() AND c.deleted_at IS NULL;
  IF conversation.id IS NULL THEN
    RETURN 0;
  END IF;
  IF conversation.user_received_seq < conversation.last_seq THEN
    UPDATE public.support_conversation c SET user_received_seq = c.last_seq WHERE c.id = conversation.id;
  END IF;
  RETURN (SELECT pg_catalog.count(*) FROM public.support_message m
           WHERE m.conversation_id = conversation.id AND m.from_support AND m.deleted_at IS NULL
             AND m.seq > conversation.user_read_seq)::integer;
END;
$$;

-- A conversa da pessoa: situação, até onde o suporte leu e as mensagens depois da posição dada.
-- Com a tela aberta (p_read), tudo o que chegou fica lido.
CREATE FUNCTION app.support_chat(p_after bigint, p_read boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
BEGIN
  PERFORM app.require_support_chat();
  SELECT c.* INTO conversation FROM public.support_conversation c
   WHERE c.user_id = app.current_user_id() AND c.deleted_at IS NULL;
  IF conversation.id IS NULL THEN
    RETURN pg_catalog.jsonb_build_object('status', 'none', 'supportReadSeq', 0, 'attendantName', NULL, 'messages', '[]'::jsonb);
  END IF;
  IF conversation.user_received_seq < conversation.last_seq OR (p_read AND conversation.user_read_seq < conversation.last_seq) THEN
    UPDATE public.support_conversation c
       SET user_received_seq = c.last_seq,
           user_read_seq = CASE WHEN p_read THEN c.last_seq ELSE c.user_read_seq END
     WHERE c.id = conversation.id;
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'status', conversation.status,
    'supportReadSeq', conversation.support_read_seq,
    'attendantName', (SELECT u.name FROM public.user_account u
                       WHERE u.id = conversation.assigned_to AND conversation.status = 'attending'),
    'messages', app.support_messages_after(conversation.id, p_after));
END;
$$;

-- A pessoa envia uma mensagem. A primeira abre a conversa na fila; numa encerrada, reabre.
CREATE FUNCTION app.send_support_message(
  p_id uuid, p_kind text, p_body text, p_mime text, p_size bigint, p_sha256 text, p_duration integer
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
  stored public.support_message;
  opened boolean := false;
BEGIN
  PERFORM app.require_support_chat();
  INSERT INTO public.support_conversation (economic_group_id, user_id)
  SELECT u.economic_group_id, u.id FROM public.user_account u WHERE u.id = app.current_user_id()
  ON CONFLICT (user_id) WHERE deleted_at IS NULL DO NOTHING;
  opened := FOUND;
  SELECT c.* INTO conversation FROM public.support_conversation c
   WHERE c.user_id = app.current_user_id() AND c.deleted_at IS NULL FOR UPDATE;
  stored := app.support_store_message(conversation, p_id, false, p_kind, p_body, p_mime, p_size, p_sha256, p_duration);
  IF stored.seq > conversation.last_seq THEN
    UPDATE public.support_conversation c
       SET last_seq = stored.seq, last_message_at = stored.sent_at,
           user_received_seq = stored.seq, user_read_seq = stored.seq,
           status = CASE WHEN c.status = 'closed' THEN 'waiting' ELSE c.status END,
           waiting_since = CASE WHEN c.status = 'closed' THEN stored.sent_at ELSE c.waiting_since END
     WHERE c.id = conversation.id;
    IF opened THEN
      PERFORM app.support_log_event(conversation, 'opened');
    ELSIF conversation.status = 'closed' THEN
      PERFORM app.support_log_event(conversation, 'reopened');
    END IF;
  END IF;
  RETURN app.support_message_json(stored);
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- Lado do suporte (Plataforma)
-- ---------------------------------------------------------------------------------------------

-- A fila: aguardando (a mais antiga primeiro), em atendimento e as 50 últimas encerradas.
CREATE FUNCTION app.support_queue() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(q.item ORDER BY q.rank, q.sort_at, q.id), '[]'::jsonb)
      FROM (
        SELECT c.id,
               CASE c.status WHEN 'waiting' THEN 0 WHEN 'attending' THEN 1 ELSE 2 END AS rank,
               -- Encerradas: a mais recente primeiro.
               CASE WHEN c.status = 'closed' THEN 'infinity'::timestamptz - (c.last_message_at - 'epoch'::timestamptz)
                    ELSE c.waiting_since END AS sort_at,
               pg_catalog.row_number() OVER (PARTITION BY c.status ORDER BY c.last_message_at DESC) AS position,
               pg_catalog.jsonb_build_object(
                 'id', c.id, 'status', c.status, 'userName', u.name, 'groupName', g.name,
                 'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(b.name ORDER BY b.name), '[]'::jsonb)
                                FROM public.user_branch ub JOIN public.branch b ON b.id = ub.branch_id AND b.deleted_at IS NULL
                               WHERE ub.user_id = u.id AND ub.deleted_at IS NULL),
                 'assignedName', a.name, 'mine', COALESCE(c.assigned_to = app.current_user_id(), false),
                 'waitingSince', c.waiting_since, 'lastMessageAt', c.last_message_at,
                 'unread', (SELECT pg_catalog.count(*) FROM public.support_message m
                             WHERE m.conversation_id = c.id AND NOT m.from_support AND m.deleted_at IS NULL
                               AND m.seq > c.support_read_seq),
                 'preview', (SELECT CASE WHEN m.kind = 'text' THEN pg_catalog.left(m.body, 80) ELSE m.kind END
                               FROM public.support_message m
                              WHERE m.conversation_id = c.id AND m.deleted_at IS NULL ORDER BY m.seq DESC LIMIT 1)) AS item
          FROM public.support_conversation c
          JOIN public.user_account u ON u.id = c.user_id
          JOIN public.economic_group g ON g.id = c.economic_group_id
          LEFT JOIN public.user_account a ON a.id = c.assigned_to
         WHERE c.deleted_at IS NULL
      ) q
     WHERE q.rank < 2 OR q.position <= 50);
END;
$$;

-- Uma conversa para o atendente: dados de quem pediu, até onde a pessoa recebeu e leu, as mensagens
-- depois da posição dada e o histórico de quem atendeu. Só o atendente dela marca como lida.
CREATE FUNCTION app.support_conversation(p_id uuid, p_after bigint, p_read boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
BEGIN
  PERFORM app.require_platform_admin();
  SELECT c.* INTO conversation FROM public.support_conversation c WHERE c.id = p_id AND c.deleted_at IS NULL;
  IF conversation.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('support_conversation %s.', p_id);
  END IF;
  IF p_read AND conversation.status = 'attending' AND conversation.assigned_to = app.current_user_id()
     AND conversation.support_read_seq < conversation.last_seq THEN
    UPDATE public.support_conversation c SET support_read_seq = c.last_seq WHERE c.id = conversation.id;
  END IF;
  RETURN (
    SELECT pg_catalog.jsonb_build_object(
      'id', conversation.id, 'status', conversation.status, 'userName', u.name, 'groupName', g.name,
      'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(b.name ORDER BY b.name), '[]'::jsonb)
                     FROM public.user_branch ub JOIN public.branch b ON b.id = ub.branch_id AND b.deleted_at IS NULL
                    WHERE ub.user_id = u.id AND ub.deleted_at IS NULL),
      'assignedName', (SELECT a.name FROM public.user_account a WHERE a.id = conversation.assigned_to),
      'mine', COALESCE(conversation.assigned_to = app.current_user_id(), false),
      'userReceivedSeq', conversation.user_received_seq, 'userReadSeq', conversation.user_read_seq,
      'messages', app.support_messages_after(conversation.id, p_after),
      'events', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'event', e.event, 'actorName', e.actor_name, 'at', e.occurred_at, 'afterSeq', e.after_seq)
                          ORDER BY e.occurred_at, e.id), '[]'::jsonb)
                   FROM public.support_event e WHERE e.conversation_id = conversation.id AND e.deleted_at IS NULL))
      FROM public.user_account u JOIN public.economic_group g ON g.id = u.economic_group_id
     WHERE u.id = conversation.user_id);
END;
$$;

CREATE FUNCTION app.support_conversation_for_update(p_id uuid) RETURNS public.support_conversation
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
BEGIN
  PERFORM app.require_platform_admin();
  SELECT c.* INTO conversation FROM public.support_conversation c WHERE c.id = p_id AND c.deleted_at IS NULL FOR UPDATE;
  IF conversation.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('support_conversation %s.', p_id);
  END IF;
  RETURN conversation;
END;
$$;

-- O atendente pega a conversa da fila (ou reabre uma encerrada para falar com a pessoa).
CREATE FUNCTION app.take_support_conversation(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation := app.support_conversation_for_update(p_id);
BEGIN
  IF conversation.status = 'attending' THEN
    IF conversation.assigned_to = app.current_user_id() THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'Esta conversa já está com outro atendente.' USING ERRCODE = 'FA597';
  END IF;
  UPDATE public.support_conversation c SET status = 'attending', assigned_to = app.current_user_id() WHERE c.id = conversation.id;
  PERFORM app.support_log_event(conversation, 'taken');
END;
$$;

-- Só o atendente da conversa responde, devolve e encerra.
CREATE FUNCTION app.require_support_attendant(p_conversation public.support_conversation) RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF p_conversation.status <> 'attending' THEN
    RAISE EXCEPTION 'Pegue a conversa da fila antes de responder.' USING ERRCODE = 'FA598';
  END IF;
  IF p_conversation.assigned_to <> app.current_user_id() THEN
    RAISE EXCEPTION 'Esta conversa já está com outro atendente.' USING ERRCODE = 'FA597';
  END IF;
END;
$$;

CREATE FUNCTION app.release_support_conversation(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation := app.support_conversation_for_update(p_id);
BEGIN
  IF conversation.status = 'waiting' THEN
    RETURN;
  END IF;
  PERFORM app.require_support_attendant(conversation);
  UPDATE public.support_conversation c SET status = 'waiting', assigned_to = NULL, waiting_since = pg_catalog.now() WHERE c.id = conversation.id;
  PERFORM app.support_log_event(conversation, 'released');
END;
$$;

-- Encerra: o atendente dela; ou qualquer atendente, se ainda está na fila.
CREATE FUNCTION app.close_support_conversation(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation := app.support_conversation_for_update(p_id);
BEGIN
  IF conversation.status = 'closed' THEN
    RETURN;
  END IF;
  IF conversation.status = 'attending' THEN
    PERFORM app.require_support_attendant(conversation);
  END IF;
  UPDATE public.support_conversation c
     SET status = 'closed', assigned_to = app.current_user_id(), support_read_seq = c.last_seq
   WHERE c.id = conversation.id;
  PERFORM app.support_log_event(conversation, 'closed');
END;
$$;

CREATE FUNCTION app.reply_support_message(
  p_conversation_id uuid, p_id uuid, p_kind text, p_body text, p_mime text, p_size bigint, p_sha256 text, p_duration integer
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation := app.support_conversation_for_update(p_conversation_id);
  stored public.support_message;
BEGIN
  PERFORM app.require_support_attendant(conversation);
  stored := app.support_store_message(conversation, p_id, true, p_kind, p_body, p_mime, p_size, p_sha256, p_duration);
  IF stored.seq > conversation.last_seq THEN
    UPDATE public.support_conversation c
       SET last_seq = stored.seq, last_message_at = stored.sent_at, support_read_seq = stored.seq
     WHERE c.id = conversation.id;
  END IF;
  RETURN app.support_message_json(stored);
END;
$$;

-- ---------------------------------------------------------------------------------------------
-- Anexos
-- ---------------------------------------------------------------------------------------------

-- Antes de a API ler o arquivo: quem envia pode enviar, e o arquivo cabe. Sem conversa: é a pessoa
-- pelo app; com conversa: é o atendente dela.
CREATE FUNCTION app.check_support_attachment(
  p_conversation_id uuid, p_kind text, p_mime text, p_size bigint, p_duration integer
) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  conversation public.support_conversation;
BEGIN
  IF p_conversation_id IS NULL THEN
    PERFORM app.require_support_chat();
  ELSE
    PERFORM app.require_platform_admin();
    SELECT c.* INTO conversation FROM public.support_conversation c WHERE c.id = p_conversation_id AND c.deleted_at IS NULL;
    IF conversation.id IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
        USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('support_conversation %s.', p_conversation_id);
    END IF;
    PERFORM app.require_support_attendant(conversation);
  END IF;
  IF p_kind IS NULL OR p_kind = 'text' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Anexo do suporte sem tipo.';
  END IF;
  PERFORM app.support_validate_content(p_kind, '', p_mime, p_size, p_duration);
END;
$$;

-- Onde está o arquivo de uma mensagem, para quem participa da conversa: a pessoa dona dela ou a plataforma.
CREATE FUNCTION app.support_message_file(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  message public.support_message;
BEGIN
  SELECT m.* INTO message
    FROM public.support_message m JOIN public.support_conversation c ON c.id = m.conversation_id
   WHERE m.id = p_id AND m.deleted_at IS NULL AND m.kind <> 'text'
     AND (app.is_platform_admin()
          OR (c.user_id = app.current_user_id() AND app.has_permission_anywhere('support.chat')));
  IF message.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('support_message %s.', p_id);
  END IF;
  IF message.file_removed_at IS NOT NULL THEN
    RAISE EXCEPTION 'Este anexo não está mais disponível.' USING ERRCODE = 'FA596';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'conversationId', message.conversation_id, 'mime', message.file_mime, 'size', message.file_size);
END;
$$;

CREATE FUNCTION app.require_support_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'support' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Rotina dos anexos do suporte.';
  END IF;
END;
$$;

-- Anexos com mais de 10 dias cujo arquivo ainda está no disco (rotina da API).
CREATE FUNCTION app.support_files_to_expire() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_support_worker();
  RETURN (
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id, 'conversationId', x.conversation_id)), '[]'::jsonb)
      FROM (
        SELECT m.id, m.conversation_id FROM public.support_message m
         WHERE m.kind <> 'text' AND m.file_removed_at IS NULL AND m.deleted_at IS NULL
           AND m.sent_at < pg_catalog.now() - interval '10 days'
         ORDER BY m.sent_at LIMIT 500
      ) x);
END;
$$;

-- A rotina tirou os arquivos do disco: as mensagens passam a mostrar "anexo expirado".
CREATE FUNCTION app.mark_support_files_removed(p_ids uuid[]) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  changed integer;
BEGIN
  PERFORM app.require_support_worker();
  UPDATE public.support_message m SET file_removed_at = pg_catalog.now()
   WHERE m.id = ANY (p_ids) AND m.kind <> 'text' AND m.file_removed_at IS NULL
     AND m.sent_at < pg_catalog.now() - interval '10 days';
  GET DIAGNOSTICS changed = ROW_COUNT;
  RETURN changed;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.support_chat_unread(), app.support_chat(bigint, boolean),
  app.send_support_message(uuid, text, text, text, bigint, text, integer),
  app.support_queue(), app.support_conversation(uuid, bigint, boolean),
  app.take_support_conversation(uuid), app.release_support_conversation(uuid), app.close_support_conversation(uuid),
  app.reply_support_message(uuid, uuid, text, text, text, bigint, text, integer),
  app.check_support_attachment(uuid, text, text, bigint, integer), app.support_message_file(uuid),
  app.support_files_to_expire(), app.mark_support_files_removed(uuid[])
  TO farmaerp_app;
