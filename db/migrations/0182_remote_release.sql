-- Up Migration

-- Etapa 6, entrega 3: liberação à distância.
--   O caixa (com internet) manda um pedido de liberação para a central: a operação (a permissão que
--   o supervisor precisa ter), o valor e o tipo de limite quando houver, quem pede e um resumo do
--   que é. Quem pode liberar aquela operação na filial vê os pedidos pendentes e aprova ou recusa;
--   a primeira resposta vale. As regras são as mesmas da liberação no balcão: permissão na filial,
--   limite cobrindo o valor e nunca o próprio pedinte.
--   O pedido vale por 5 minutos; aprovado, o caixa tem 5 minutos para usar, uma única vez.
--   O resumo não leva dado pessoal de cliente: é montado pelo caixa com a operação e o produto.

CREATE TABLE release_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  requested_by uuid NOT NULL REFERENCES user_account (id),
  -- Permissão que quem libera precisa ter na filial.
  permission_code text NOT NULL CONSTRAINT release_request_permission_check CHECK (permission_code ~ '^[a-z_]+\.[a-z_]+$'),
  -- Tipo de limite e valor, quando a operação tem teto por perfil (desconto, fiado...).
  limit_type_id uuid REFERENCES limit_type (id),
  value numeric(14, 2),
  description text NOT NULL CONSTRAINT release_request_description_check
    CHECK (btrim(description) <> '' AND char_length(description) <= 200),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT release_request_status_check
    CHECK (status IN ('pending', 'approved', 'denied', 'canceled')),
  expires_at timestamptz NOT NULL,
  answered_by uuid REFERENCES user_account (id),
  answered_at timestamptz,
  answer_reason text CONSTRAINT release_request_reason_check CHECK (answer_reason IS NULL OR char_length(answer_reason) <= 500),
  consumed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT release_request_value_check CHECK ((limit_type_id IS NULL) = (value IS NULL) AND (value IS NULL OR value > 0)),
  CONSTRAINT release_request_answer_check CHECK (
    (status IN ('pending', 'canceled') AND answered_by IS NULL AND answered_at IS NULL)
    OR (status IN ('approved', 'denied') AND answered_by IS NOT NULL AND answered_at IS NOT NULL AND answered_by <> requested_by)
  ),
  CONSTRAINT release_request_consumed_check CHECK (consumed_at IS NULL OR status = 'approved')
);
CREATE INDEX release_request_pending_idx ON release_request (branch_id, expires_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX release_request_economic_group_id_idx ON release_request (economic_group_id, created_at);
CREATE INDEX release_request_terminal_id_idx ON release_request (terminal_id);
CREATE INDEX release_request_requested_by_idx ON release_request (requested_by);
CREATE INDEX release_request_answered_by_idx ON release_request (answered_by);
CREATE INDEX release_request_limit_type_id_idx ON release_request (limit_type_id);
CALL app.apply_table_standard('public.release_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON release_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'requested_by', 'permission_code', 'limit_type_id', 'value', 'description');
CREATE POLICY release_request_select ON release_request FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_release_request WITH (security_invoker = true) AS SELECT * FROM release_request WHERE deleted_at IS NULL;
GRANT SELECT ON release_request, v_release_request TO farmaerp_app;

-- Situação do pedido como o caixa e a retaguarda mostram: pendente vencido vira "expired"; aprovado
-- já usado vira "used"; aprovado e não usado em 5 minutos também vence.
CREATE FUNCTION app.release_request_state(p_request public.release_request) RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_request.status = 'pending' AND p_request.expires_at <= pg_catalog.now() THEN 'expired'
    WHEN p_request.status = 'approved' AND p_request.consumed_at IS NOT NULL THEN 'used'
    WHEN p_request.status = 'approved' AND p_request.answered_at + interval '5 minutes' <= pg_catalog.now() THEN 'expired'
    ELSE p_request.status
  END
$$;

-- O que o caixa recebe sobre o pedido dele.
CREATE FUNCTION app.release_request_pdv_json(p_request public.release_request) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p_request.id,
    'status', app.release_request_state(p_request),
    'expiresAt', CASE WHEN p_request.status = 'approved' THEN p_request.answered_at + interval '5 minutes' ELSE p_request.expires_at END,
    'releasedBy', CASE WHEN p_request.status = 'approved' THEN
      (SELECT pg_catalog.jsonb_build_object('id', u.id, 'name', u.name) FROM public.user_account u WHERE u.id = p_request.answered_by) END,
    'answeredByName', (SELECT u.name FROM public.user_account u WHERE u.id = p_request.answered_by),
    'reason', p_request.answer_reason
  )
$$;

-- O caixa pede a liberação. p_data: id (opcional, gerado pelo caixa: repetir o envio não duplica),
-- operatorId, permission, limitType e value (os dois ou nenhum) e description.
-- Um pedido novo cancela o pendente anterior do mesmo terminal.
CREATE FUNCTION app.pdv_release_request(p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  v_group uuid;
  v_id uuid;
  v_operator uuid;
  v_permission text := pg_catalog.btrim(COALESCE(p_data ->> 'permission', ''));
  v_limit_code text := NULLIF(pg_catalog.btrim(COALESCE(p_data ->> 'limitType', '')), '');
  v_limit uuid;
  v_value numeric;
  v_description text := pg_catalog.btrim(COALESCE(p_data ->> 'description', ''));
  v_row public.release_request;
BEGIN
  SELECT co.economic_group_id INTO v_group
    FROM public.branch b JOIN public.company co ON co.id = b.company_id WHERE b.id = terminal_row.branch_id;
  BEGIN
    v_id := NULLIF(p_data ->> 'id', '')::uuid;
    v_operator := (p_data ->> 'operatorId')::uuid;
    v_value := NULLIF(p_data ->> 'value', '')::numeric;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Pedido de liberação fora do formato.';
  END;

  IF v_id IS NOT NULL THEN
    SELECT r.* INTO v_row FROM public.release_request r WHERE r.id = v_id;
    IF FOUND THEN
      IF v_row.terminal_id <> terminal_row.id THEN
        RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Pedido de outro terminal.';
      END IF;
      RETURN app.release_request_pdv_json(v_row);
    END IF;
  END IF;

  IF v_operator IS NULL OR v_description = '' OR pg_catalog.char_length(v_description) > 200
     OR (v_limit_code IS NULL) <> (v_value IS NULL) OR v_value <= 0 OR v_value > 999999999.99
     OR v_value <> pg_catalog.round(v_value, 2)
     OR NOT EXISTS (SELECT 1 FROM public.permission p WHERE p.code = v_permission AND p.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Pedido de liberação incompleto.';
  END IF;
  PERFORM 1 FROM public.user_account u
    WHERE u.id = v_operator AND u.economic_group_id = v_group AND u.deleted_at IS NULL AND u.is_active;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Operador do pedido não encontrado.';
  END IF;
  IF v_limit_code IS NOT NULL THEN
    SELECT t.id INTO v_limit FROM public.limit_type t WHERE t.code = v_limit_code AND t.deleted_at IS NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tipo de limite desconhecido.';
    END IF;
  END IF;

  UPDATE public.release_request SET status = 'canceled'
   WHERE terminal_id = terminal_row.id AND status = 'pending' AND deleted_at IS NULL;

  INSERT INTO public.release_request (
    id, economic_group_id, branch_id, terminal_id, requested_by, permission_code, limit_type_id, value, description, expires_at
  ) VALUES (
    COALESCE(v_id, pg_catalog.uuidv7()), v_group, terminal_row.branch_id, terminal_row.id, v_operator, v_permission, v_limit, v_value,
    v_description, pg_catalog.now() + interval '5 minutes'
  ) RETURNING * INTO v_row;
  RETURN app.release_request_pdv_json(v_row);
END;
$$;

-- Acha o pedido do próprio terminal (travado para mudar).
CREATE FUNCTION app.pdv_release_request_row(p_id uuid) RETURNS public.release_request
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  v_row public.release_request;
BEGIN
  SELECT r.* INTO v_row FROM public.release_request r
   WHERE r.id = p_id AND r.terminal_id = terminal_row.id AND r.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('release_request %s.', p_id);
  END IF;
  RETURN v_row;
END;
$$;

-- O caixa consulta o pedido enquanto espera.
CREATE FUNCTION app.pdv_release_request_status(p_id uuid) RETURNS jsonb
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.release_request_pdv_json(app.pdv_release_request_row(p_id))
$$;

-- O caixa usa a liberação aprovada: vale uma vez só e dentro do prazo.
CREATE FUNCTION app.pdv_release_request_consume(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.release_request := app.pdv_release_request_row(p_id);
  v_state text := app.release_request_state(v_row);
BEGIN
  IF v_state = 'expired' THEN
    RAISE EXCEPTION 'Este pedido de liberação expirou.' USING ERRCODE = 'FA535', DETAIL = pg_catalog.format('release_request %s.', p_id);
  ELSIF v_state <> 'approved' THEN
    RAISE EXCEPTION 'Esta liberação não está disponível.'
      USING ERRCODE = 'FA537', DETAIL = pg_catalog.format('release_request %s em %s.', p_id, v_state);
  END IF;
  UPDATE public.release_request SET consumed_at = pg_catalog.now() WHERE id = p_id RETURNING * INTO v_row;
  RETURN app.release_request_pdv_json(v_row);
END;
$$;

-- O caixa desiste do pedido que ainda está pendente.
CREATE FUNCTION app.pdv_release_request_cancel(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.release_request := app.pdv_release_request_row(p_id);
BEGIN
  IF v_row.status = 'pending' THEN
    UPDATE public.release_request SET status = 'canceled' WHERE id = p_id;
  END IF;
END;
$$;

-- Pedidos para quem está logado: os pendentes que a pessoa pode responder (tem a permissão da
-- operação na filial e não é quem pediu) e os últimos respondidos — os dela e, com releases.view,
-- os da filial.
CREATE FUNCTION app.release_requests() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH visible AS (
    SELECT r.*, app.release_request_state(r) AS state, b.name AS branch_name, t.name AS terminal_name, t.number AS terminal_number,
           req.name AS requester_name, ans.name AS answered_by_name, p.name AS permission_name, lt.name AS limit_name, lt.unit,
           CASE WHEN r.limit_type_id IS NULL THEN NULL
                ELSE app.user_limit(app.current_user_id(), r.branch_id, lt.code) END AS my_limit,
           lt.id IS NOT NULL AS has_limit
      FROM public.release_request r
      JOIN public.branch b ON b.id = r.branch_id
      JOIN public.terminal t ON t.id = r.terminal_id
      JOIN public.user_account req ON req.id = r.requested_by
      LEFT JOIN public.user_account ans ON ans.id = r.answered_by
      LEFT JOIN public.permission p ON p.code = r.permission_code AND p.deleted_at IS NULL
      LEFT JOIN public.limit_type lt ON lt.id = r.limit_type_id
     WHERE r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL
       AND r.created_at > pg_catalog.now() - interval '7 days'
  ), shaped AS (
    SELECT v.status, v.state, v.created_at, v.answered_at, v.answered_by, v.branch_id, v.permission_code, v.requested_by,
           pg_catalog.jsonb_build_object(
             'id', v.id, 'createdAt', v.created_at, 'expiresAt', v.expires_at, 'status', v.state,
             'branchName', v.branch_name, 'terminalName', COALESCE(v.terminal_name, 'Caixa ' || v.terminal_number::text, 'Caixa'),
             'requesterName', v.requester_name, 'permission', v.permission_code,
             'operation', COALESCE(v.permission_name, v.permission_code), 'limitName', v.limit_name, 'unit', v.unit,
             'value', v.value, 'description', v.description,
             'coversLimit', NOT v.has_limit OR v.my_limit IS NULL OR v.value <= v.my_limit,
             'answeredByName', v.answered_by_name, 'answeredAt', v.answered_at, 'reason', v.answer_reason
           ) AS item
      FROM visible v
  )
  SELECT pg_catalog.jsonb_build_object(
    'pending', COALESCE((
      SELECT pg_catalog.jsonb_agg(s.item ORDER BY s.created_at)
        FROM shaped s
       WHERE s.state = 'pending' AND s.requested_by <> app.current_user_id()
         AND app.has_permission(s.permission_code, s.branch_id)
    ), '[]'::jsonb),
    'recent', COALESCE((
      SELECT pg_catalog.jsonb_agg(x.item ORDER BY x.answered_at DESC)
        FROM (
          SELECT s.item, s.answered_at FROM shaped s
           WHERE s.status IN ('approved', 'denied')
             AND (s.answered_by = app.current_user_id() OR app.has_permission('releases.view', s.branch_id))
           ORDER BY s.answered_at DESC LIMIT 50
        ) x
    ), '[]'::jsonb)
  )
$$;

-- Aprova ou recusa. A senha de quem responde é conferida pela API antes. Recusar pede o motivo.
CREATE FUNCTION app.answer_release_request(p_id uuid, p_approve boolean, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_row public.release_request;
  v_limit numeric;
  v_reason text := NULLIF(pg_catalog.btrim(COALESCE(p_reason, '')), '');
BEGIN
  SELECT r.* INTO v_row FROM public.release_request r
   WHERE r.id = p_id AND r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND OR v_user IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('release_request %s.', p_id);
  END IF;
  IF p_approve IS NULL OR pg_catalog.char_length(COALESCE(v_reason, '')) > 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Resposta do pedido de liberação.';
  END IF;
  IF v_row.requested_by = v_user THEN
    RAISE EXCEPTION 'Quem pede não pode liberar para si mesmo.' USING ERRCODE = 'FA950', DETAIL = pg_catalog.format('Usuário %s.', v_user);
  END IF;
  IF NOT app.has_permission(v_row.permission_code, v_row.branch_id) THEN
    RAISE EXCEPTION 'Você não pode liberar esta operação nesta filial.'
      USING ERRCODE = 'FA538', DETAIL = pg_catalog.format('Usuário %s sem %s na filial %s.', v_user, v_row.permission_code, v_row.branch_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RAISE EXCEPTION 'Este pedido de liberação já foi respondido.'
      USING ERRCODE = 'FA536', DETAIL = pg_catalog.format('release_request %s em %s.', p_id, v_row.status);
  END IF;
  IF v_row.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION 'Este pedido de liberação expirou.' USING ERRCODE = 'FA535', DETAIL = pg_catalog.format('release_request %s.', p_id);
  END IF;
  IF p_approve AND v_row.limit_type_id IS NOT NULL THEN
    v_limit := app.user_limit(v_user, v_row.branch_id, (SELECT t.code FROM public.limit_type t WHERE t.id = v_row.limit_type_id));
    IF v_limit IS NOT NULL AND v_row.value > v_limit THEN
      RAISE EXCEPTION 'O seu limite não cobre o valor deste pedido.'
        USING ERRCODE = 'FA539', DETAIL = pg_catalog.format('Valor %s, limite %s.', v_row.value, v_limit);
    END IF;
  END IF;
  IF NOT p_approve THEN
    v_reason := app.require_reason(v_reason);
  END IF;
  UPDATE public.release_request
     SET status = CASE WHEN p_approve THEN 'approved' ELSE 'denied' END,
         answered_by = v_user, answered_at = pg_catalog.now(), answer_reason = v_reason
   WHERE id = p_id;
  RETURN pg_catalog.jsonb_build_object('id', p_id, 'status', CASE WHEN p_approve THEN 'approved' ELSE 'denied' END);
END;
$$;

GRANT EXECUTE ON FUNCTION app.pdv_release_request(jsonb), app.pdv_release_request_status(uuid),
  app.pdv_release_request_consume(uuid), app.pdv_release_request_cancel(uuid), app.release_requests(),
  app.answer_release_request(uuid, boolean, text) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
