-- Up Migration

-- PIN do cliente (tela do cliente, etapa 3). O CPF só identifica; os saldos (cashback, parcelas do
-- crediário e limite) aparecem no tablet depois do PIN, sempre com internet. O PIN aberto só passa
-- pela API, que faz e confere o hash: o banco guarda o hash, conta os erros e bloqueia.
CREATE TABLE customer_pin (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  pin_hash text NOT NULL CONSTRAINT customer_pin_hash_check CHECK (
    pin_hash ~ '^pbkdf2-sha256\$[0-9]{6,7}\$[A-Za-z0-9+/]{22}==\$[A-Za-z0-9+/]{43}=$'
  ),
  failed_count integer NOT NULL DEFAULT 0 CONSTRAINT customer_pin_failed_check CHECK (failed_count BETWEEN 0 AND 5),
  locked_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX customer_pin_customer_key ON customer_pin (customer_id) WHERE deleted_at IS NULL;
CREATE INDEX customer_pin_economic_group_id_idx ON customer_pin (economic_group_id);
CALL app.apply_table_standard('public.customer_pin');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_pin
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'customer_id');
CREATE POLICY customer_pin_select ON customer_pin FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_customer_pin WITH (security_invoker = true) AS SELECT * FROM customer_pin WHERE deleted_at IS NULL;

-- Quem criou ou trocou o PIN, em qual caixa, e os bloqueios.
CREATE TABLE customer_pin_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  kind text NOT NULL CONSTRAINT customer_pin_event_kind_check CHECK (kind IN ('created', 'reset', 'locked')),
  operator_id uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT customer_pin_event_operator_check CHECK ((kind = 'locked') = (operator_id IS NULL))
);
CREATE INDEX customer_pin_event_customer_idx ON customer_pin_event (customer_id, created_at DESC);
CREATE INDEX customer_pin_event_economic_group_id_idx ON customer_pin_event (economic_group_id);
CREATE INDEX customer_pin_event_terminal_id_idx ON customer_pin_event (terminal_id);
CREATE INDEX customer_pin_event_operator_id_idx ON customer_pin_event (operator_id);
CALL app.apply_table_standard('public.customer_pin_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_pin_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'customer_id', 'terminal_id', 'kind', 'operator_id', 'deleted_at'
  );
CREATE POLICY customer_pin_event_select ON customer_pin_event FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_customer_pin_event WITH (security_invoker = true) AS SELECT * FROM customer_pin_event WHERE deleted_at IS NULL;

-- Permissão nova: só o Administrador começa com ela (os outros perfis, em /perfis).
INSERT INTO permission (code, module, name) VALUES
  ('customers.pin', 'Clientes', 'Criar e trocar o PIN do cliente');

-- Cliente do grupo do terminal; de outro grupo, não existe (FA006).
CREATE FUNCTION app.pdv_pin_customer_group(p_terminal public.terminal, p_customer_id uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid;
BEGIN
  SELECT co.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company co ON co.id = b.company_id
    JOIN public.customer c ON c.economic_group_id = co.economic_group_id AND c.id = p_customer_id AND c.deleted_at IS NULL
   WHERE b.id = p_terminal.branch_id;
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  RETURN group_id;
END;
$$;

-- O tablet pergunta se pede o PIN ou se o cliente precisa falar com o operador.
CREATE FUNCTION app.pdv_customer_pin_status(p_customer_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.pdv_pin_customer_group(app.require_active_terminal(), p_customer_id);
  RETURN pg_catalog.jsonb_build_object(
    'hasPin', EXISTS (SELECT 1 FROM public.customer_pin p WHERE p.customer_id = p_customer_id AND p.deleted_at IS NULL),
    'locked', EXISTS (SELECT 1 FROM public.customer_pin p
                       WHERE p.customer_id = p_customer_id AND p.deleted_at IS NULL AND p.locked_until > pg_catalog.now()));
END;
$$;

CREATE FUNCTION app.require_customer_pin_operator(p_terminal public.terminal, p_operator_id uuid, p_group_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_operator_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_account u
        WHERE u.id = p_operator_id AND u.economic_group_id = p_group_id AND u.deleted_at IS NULL AND u.is_active
     ) OR NOT app.user_has_permission(p_operator_id, 'customers.pin', p_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'PIN do cliente sem operador com customers.pin.';
  END IF;
END;
$$;

-- Cria ou troca o PIN (hash feito pela API). Trocar também desfaz o bloqueio.
CREATE FUNCTION app.pdv_set_customer_pin(p_operator_id uuid, p_customer_id uuid, p_pin_hash text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid := app.pdv_pin_customer_group(terminal_row, p_customer_id);
  existed boolean;
BEGIN
  PERFORM app.require_customer_pin_operator(terminal_row, p_operator_id, group_id);
  -- Uma troca por vez para o mesmo cliente.
  PERFORM 1 FROM public.customer c WHERE c.id = p_customer_id FOR UPDATE;
  UPDATE public.customer_pin SET pin_hash = p_pin_hash, failed_count = 0, locked_until = NULL
   WHERE customer_id = p_customer_id AND deleted_at IS NULL;
  existed := FOUND;
  IF NOT existed THEN
    INSERT INTO public.customer_pin (economic_group_id, customer_id, pin_hash) VALUES (group_id, p_customer_id, p_pin_hash);
  END IF;
  INSERT INTO public.customer_pin_event (economic_group_id, customer_id, terminal_id, kind, operator_id)
  VALUES (group_id, p_customer_id, terminal_row.id, CASE WHEN existed THEN 'reset' ELSE 'created' END, p_operator_id);
END;
$$;

-- Conta a tentativa ANTES de a API conferir (tentativas ao mesmo tempo não passam de 5) e devolve o
-- hash. No quinto erro seguido, 15 minutos de bloqueio em toda a rede. O acerto zera a conta.
CREATE FUNCTION app.pdv_customer_pin_attempt(p_customer_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  pin public.customer_pin;
  tries integer;
BEGIN
  PERFORM app.pdv_pin_customer_group(terminal_row, p_customer_id);
  SELECT p.* INTO pin FROM public.customer_pin p WHERE p.customer_id = p_customer_id AND p.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('status', 'none');
  ELSIF pin.locked_until > pg_catalog.now() THEN
    RETURN pg_catalog.jsonb_build_object('status', 'locked');
  END IF;
  -- Bloqueio vencido: a conta recomeça.
  tries := CASE WHEN pin.locked_until IS NULL THEN pin.failed_count ELSE 0 END + 1;
  UPDATE public.customer_pin
     SET failed_count = tries, locked_until = CASE WHEN tries >= 5 THEN pg_catalog.now() + interval '15 minutes' END
   WHERE id = pin.id;
  RETURN pg_catalog.jsonb_build_object('status', 'check', 'hash', pin.pin_hash, 'lastTry', tries >= 5);
END;
$$;

-- O quinto PIN estava mesmo errado (conferido pela API): registra o bloqueio.
CREATE FUNCTION app.pdv_customer_pin_locked(p_customer_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  INSERT INTO public.customer_pin_event (economic_group_id, customer_id, terminal_id, kind)
  SELECT app.pdv_pin_customer_group(terminal_row, p_customer_id), p_customer_id, terminal_row.id, 'locked'
    FROM public.customer_pin p
   WHERE p.customer_id = p_customer_id AND p.deleted_at IS NULL AND p.locked_until > pg_catalog.now();
END;
$$;

-- PIN certo (conferido pela API): zera os erros e devolve só o que o tablet mostra. p_hash prova que
-- o PIN não foi trocado no meio.
CREATE FUNCTION app.pdv_customer_balances(p_customer_id uuid, p_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  account public.credit_account;
  policy jsonb;
  summary jsonb;
  result jsonb := '{}'::jsonb;
BEGIN
  PERFORM app.pdv_pin_customer_group(terminal_row, p_customer_id);
  UPDATE public.customer_pin SET failed_count = 0, locked_until = NULL
   WHERE customer_id = p_customer_id AND pin_hash = p_hash AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O PIN não confere.' USING ERRCODE = 'FA517';
  END IF;
  IF app.cashback_consent_at(p_customer_id, pg_catalog.now()) THEN
    result := result || pg_catalog.jsonb_build_object('cashback', app.cashback_balance(p_customer_id));
  END IF;
  SELECT a.* INTO account FROM public.credit_account a WHERE a.customer_id = p_customer_id AND a.deleted_at IS NULL;
  IF FOUND THEN
    policy := app.credit_policy_json(account.home_branch_id);
    summary := app.credit_summary(account, today);
    result := result || pg_catalog.jsonb_build_object('credit', pg_catalog.jsonb_build_object(
      'limit', account.credit_limit,
      'available', CASE
        WHEN account.status = 'blocked' OR (summary ->> 'blocked_by_overdue')::boolean THEN 0
        ELSE (summary ->> 'available')::numeric END,
      'installments', (
        SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'dueDate', s.value -> 'due_date',
                 'amount', (p.position ->> 'principal')::numeric + (p.position ->> 'fee')::numeric + (p.position ->> 'interest')::numeric,
                 'overdue', (s.value ->> 'due_date')::date < today) ORDER BY s.value ->> 'due_date', s.ordinality), '[]'::jsonb)
          FROM pg_catalog.jsonb_array_elements(app.credit_states(account.id)) WITH ORDINALITY s
         CROSS JOIN LATERAL (SELECT app.credit_position(s.value, today, policy) AS position) p)));
  END IF;
  RETURN result;
END;
$$;

REVOKE ALL ON FUNCTION app.pdv_pin_customer_group(public.terminal, uuid),
  app.require_customer_pin_operator(public.terminal, uuid, uuid),
  app.pdv_customer_pin_status(uuid), app.pdv_set_customer_pin(uuid, uuid, text),
  app.pdv_customer_pin_attempt(uuid), app.pdv_customer_pin_locked(uuid), app.pdv_customer_balances(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_customer_pin_status(uuid), app.pdv_set_customer_pin(uuid, uuid, text),
  app.pdv_customer_pin_attempt(uuid), app.pdv_customer_pin_locked(uuid), app.pdv_customer_balances(uuid, text) TO farmaerp_app;
