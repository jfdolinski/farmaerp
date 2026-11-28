-- Up Migration

-- E-mail da filial (parte 3b): busca da nota de entrada pela chave de acesso. Quem tem
-- purchases.manage digita a chave na retaguarda; a rotina do download registra a ciência da
-- operação com o certificado da filial e consulta a chave na Sefaz até o XML completo chegar.
-- A nota que chega assim tem origem 'key' (já vem confirmada) e a chegada fica na auditoria.
-- A consulta gasta o mesmo limite por hora da filial que as outras consultas pela chave.

CREATE TABLE purchase_key_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  access_key text NOT NULL CONSTRAINT purchase_key_request_access_key_check CHECK (
    app.is_valid_access_key(access_key) AND pg_catalog.substr(access_key, 21, 2) = '55'
  ),
  requested_by uuid REFERENCES user_account (id),
  -- pending: esperando a Sefaz; done: a nota chegou; failed: a Sefaz recusou (não tenta mais).
  status text NOT NULL DEFAULT 'pending' CONSTRAINT purchase_key_request_status_check CHECK (status IN ('pending', 'done', 'failed')),
  awareness_at timestamptz,
  awareness_protocol text CONSTRAINT purchase_key_request_awareness_protocol_check CHECK (awareness_protocol ~ '^[0-9]{15}$'),
  attempts smallint NOT NULL DEFAULT 0 CONSTRAINT purchase_key_request_attempts_check CHECK (attempts >= 0),
  last_query_at timestamptz,
  last_status text CONSTRAINT purchase_key_request_last_status_check CHECK (last_status ~ '^[0-9]{3}$'),
  message text CONSTRAINT purchase_key_request_message_check CHECK (btrim(message) <> '' AND length(message) <= 500),
  invoice_id uuid REFERENCES purchase_invoice (id),
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_key_request_finished_check CHECK ((status = 'pending') = (finished_at IS NULL)),
  CONSTRAINT purchase_key_request_done_check CHECK ((status = 'done') = (invoice_id IS NOT NULL))
);
-- Uma busca em andamento por chave e filial.
CREATE UNIQUE INDEX purchase_key_request_pending_key ON purchase_key_request (branch_id, access_key)
  WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX purchase_key_request_economic_group_id_idx ON purchase_key_request (economic_group_id, access_key);
CREATE INDEX purchase_key_request_branch_id_idx ON purchase_key_request (branch_id, created_at DESC);
CREATE INDEX purchase_key_request_queue_idx ON purchase_key_request (last_query_at NULLS FIRST) WHERE status = 'pending' AND deleted_at IS NULL;
CALL app.apply_table_standard('public.purchase_key_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_key_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'access_key', 'requested_by');
CREATE POLICY purchase_key_request_select ON purchase_key_request FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_key_request WITH (security_invoker = true) AS SELECT * FROM purchase_key_request WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_key_request, v_purchase_key_request TO farmaerp_app;

-- Pede a busca. A chave precisa ser de NF-e (modelo 55) com dígito certo, a nota ainda não pode
-- estar no sistema e a filial precisa de certificado válido. Pedir de novo a mesma chave em
-- andamento devolve o mesmo pedido.
CREATE FUNCTION app.request_purchase_by_key(p_branch_id uuid, p_access_key text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  key text := pg_catalog.regexp_replace(pg_catalog.upper(COALESCE(p_access_key, '')), '[^0-9A-Z]', '', 'g');
  group_id uuid;
  result_id uuid;
BEGIN
  PERFORM app.require_invoice_branch(p_branch_id);
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF NOT app.is_valid_access_key(key) OR pg_catalog.substr(key, 21, 2) <> '55' THEN
    RAISE EXCEPTION 'A chave de acesso é inválida.'
      USING ERRCODE = 'FA646', DETAIL = 'Chave fora do padrão, com dígito errado ou de outro modelo.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.purchase_invoice i
     WHERE i.economic_group_id = group_id AND i.access_key = key AND i.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Esta nota já foi importada.'
      USING ERRCODE = 'FA929', DETAIL = 'Busca pela chave de nota já no sistema.';
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.branch_certificate bc
     WHERE bc.branch_id = p_branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
  ) THEN
    RAISE EXCEPTION 'A filial não tem certificado digital válido.'
      USING ERRCODE = 'FA943', DETAIL = pg_catalog.format('Filial %s.', p_branch_id);
  END IF;
  SELECT r.id INTO result_id FROM public.purchase_key_request r
   WHERE r.branch_id = p_branch_id AND r.access_key = key AND r.status = 'pending' AND r.deleted_at IS NULL;
  IF FOUND THEN
    RETURN result_id;
  END IF;
  -- O limite de consultas por hora fica no estado do download da filial, ligado ou não.
  INSERT INTO public.branch_dfe_sync (economic_group_id, branch_id, enabled)
  VALUES (group_id, p_branch_id, false)
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL DO NOTHING;
  INSERT INTO public.purchase_key_request (economic_group_id, branch_id, access_key, requested_by)
  VALUES (group_id, p_branch_id, key, app.current_user_id())
  RETURNING id INTO result_id;
  RETURN result_id;
END;
$$;
REVOKE ALL ON FUNCTION app.request_purchase_by_key(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.request_purchase_by_key(uuid, text) TO farmaerp_app;

-- Buscas recentes das filiais que o usuário vê.
CREATE FUNCTION app.purchase_key_requests(p_branch_id uuid DEFAULT NULL)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, access_key text, status text, awareness_at timestamptz,
  attempts smallint, last_query_at timestamptz, message text, invoice_id uuid, requested_by_name text,
  created_at timestamptz, finished_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.id, r.branch_id, b.name, r.access_key, r.status, r.awareness_at, r.attempts, r.last_query_at, r.message,
         r.invoice_id, u.name, r.created_at, r.finished_at
    FROM public.purchase_key_request r
    JOIN public.branch b ON b.id = r.branch_id
    LEFT JOIN public.user_account u ON u.id = r.requested_by
   WHERE r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL
     AND (p_branch_id IS NULL OR r.branch_id = p_branch_id)
     AND (app.has_permission('purchases.view', r.branch_id) OR app.has_permission('purchases.manage', r.branch_id))
   ORDER BY r.created_at DESC, r.id DESC
   LIMIT 30
$$;
REVOKE ALL ON FUNCTION app.purchase_key_requests(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_key_requests(uuid) TO farmaerp_app;

-- Buscas pela chave para a rotina do download. A primeira tentativa sai na hora; as seguintes
-- esperam 10 minutos a mais a cada vez (até 1 hora). Depois de 12 tentativas a busca para, para
-- não gastar o limite da filial com uma chave que a Sefaz não libera. A ciência não gasta o
-- limite (é outro serviço da Sefaz); a consulta gasta.
CREATE FUNCTION app.dfe_claim_key_requests(p_limit integer DEFAULT 10)
RETURNS TABLE (
  request_id uuid, branch_id uuid, company_id uuid, cnpj text, state text, access_key text, needs_awareness boolean,
  encrypted_pfx bytea, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  candidate public.purchase_key_request;
  sync public.branch_dfe_sync;
  taken integer := 0;
BEGIN
  PERFORM app.require_dfe_worker();
  FOR candidate IN
    SELECT r.* FROM public.purchase_key_request r
     WHERE r.status = 'pending' AND r.deleted_at IS NULL
       AND (r.last_query_at IS NULL
            OR r.last_query_at < pg_catalog.now() - pg_catalog.make_interval(mins => LEAST(10 * GREATEST(r.attempts, 1), 60)))
     ORDER BY r.last_query_at NULLS FIRST, r.id
     FOR UPDATE SKIP LOCKED
  LOOP
    EXIT WHEN taken >= LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50);
    IF candidate.attempts >= 12 THEN
      UPDATE public.purchase_key_request
         SET status = 'failed', finished_at = pg_catalog.clock_timestamp(),
             message = 'A Sefaz não liberou o XML depois de 12 tentativas. Confira a chave ou peça o XML ao fornecedor.'
       WHERE id = candidate.id;
      CONTINUE;
    END IF;
    SELECT * INTO sync FROM public.branch_dfe_sync s
     WHERE s.branch_id = candidate.branch_id AND s.deleted_at IS NULL
     FOR UPDATE;
    CONTINUE WHEN NOT FOUND;
    IF sync.query_window_start IS NULL OR sync.query_window_start < pg_catalog.now() - interval '1 hour' THEN
      UPDATE public.branch_dfe_sync SET query_window_start = pg_catalog.now(), query_count = 0 WHERE id = sync.id;
      sync.query_count := 0;
    END IF;
    CONTINUE WHEN sync.query_count >= 15;
    CONTINUE WHEN NOT EXISTS (
      SELECT 1 FROM public.branch_certificate bc
       WHERE bc.branch_id = candidate.branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
    );
    UPDATE public.branch_dfe_sync SET query_count = query_count + 1 WHERE id = sync.id;
    UPDATE public.purchase_key_request SET last_query_at = pg_catalog.now(), attempts = attempts + 1 WHERE id = candidate.id;
    taken := taken + 1;
    RETURN QUERY
      SELECT candidate.id, b.id, b.company_id, b.cnpj::text, b.state::text, candidate.access_key,
             candidate.awareness_at IS NULL, bc.encrypted_pfx, bc.encrypted_password
        FROM public.branch b
        JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
       WHERE b.id = candidate.branch_id;
  END LOOP;
END;
$$;
REVOKE ALL ON FUNCTION app.dfe_claim_key_requests(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dfe_claim_key_requests(integer) TO farmaerp_app;

-- A Sefaz registrou a ciência da busca. O resumo da mesma nota, se já chegou, fica com a ciência também.
CREATE FUNCTION app.dfe_key_awareness(p_request_id uuid, p_protocol text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  request public.purchase_key_request;
BEGIN
  PERFORM app.require_dfe_worker();
  UPDATE public.purchase_key_request
     SET awareness_at = COALESCE(awareness_at, pg_catalog.clock_timestamp()),
         awareness_protocol = COALESCE(awareness_protocol, NULLIF(p_protocol, ''))
   WHERE id = p_request_id AND status = 'pending' AND deleted_at IS NULL
  RETURNING * INTO request;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  UPDATE public.purchase_invoice_summary
     SET awareness_at = pg_catalog.clock_timestamp(), awareness_by = request.requested_by,
         awareness_protocol = NULLIF(p_protocol, '')
   WHERE branch_id = request.branch_id AND access_key = request.access_key AND deleted_at IS NULL AND awareness_at IS NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.dfe_key_awareness(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dfe_key_awareness(uuid, text) TO farmaerp_app;

-- O que a Sefaz respondeu à busca quando o XML não chegou.
--   137 (nada ainda) e 138 só com o resumo: tenta de novo mais tarde.
--   656 (consumo indevido): a hora da filial fica cheia a partir de agora.
--   Qualquer outra resposta, na ciência ou na consulta: a Sefaz recusou e a busca para.
--   Código do catálogo (FA...): o XML chegou, mas não entrou (ex.: nota de outra rede); a busca para.
CREATE FUNCTION app.dfe_key_result(p_request_id uuid, p_status text, p_message text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  request public.purchase_key_request;
  status_code text := CASE WHEN p_status ~ '^[0-9]{3}$' THEN p_status END;
  reason text := pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500);
BEGIN
  PERFORM app.require_dfe_worker();
  SELECT * INTO request FROM public.purchase_key_request r
   WHERE r.id = p_request_id AND r.status = 'pending' AND r.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  -- O resumo que chegou nesta consulta já teve a ciência pela busca.
  IF request.awareness_at IS NOT NULL THEN
    UPDATE public.purchase_invoice_summary
       SET awareness_at = request.awareness_at, awareness_by = request.requested_by, awareness_protocol = request.awareness_protocol
     WHERE branch_id = request.branch_id AND access_key = request.access_key AND deleted_at IS NULL AND awareness_at IS NULL;
  END IF;
  IF status_code = '656' THEN
    UPDATE public.branch_dfe_sync SET query_window_start = pg_catalog.now(), query_count = 15
     WHERE branch_id = request.branch_id AND deleted_at IS NULL;
  END IF;
  IF (status_code IS NULL AND COALESCE(p_status, '') !~ '^FA[0-9]{3}$') OR status_code IN ('137', '138', '656') THEN
    UPDATE public.purchase_key_request
       SET last_status = COALESCE(status_code, last_status),
           message = COALESCE(reason, message)
     WHERE id = request.id;
  ELSE
    UPDATE public.purchase_key_request
       SET status = 'failed', finished_at = pg_catalog.clock_timestamp(), last_status = status_code,
           message = COALESCE(reason, 'A Sefaz não liberou esta nota.')
     WHERE id = request.id;
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.dfe_key_result(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dfe_key_result(uuid, text, text) TO farmaerp_app;

-- XML completo que veio da Sefaz. Se a chave estava sendo buscada, a nota entra pela chave
-- (origem 'key', já confirmada) e a busca termina.
CREATE OR REPLACE FUNCTION app.dfe_import_invoice(
  p_branch_id uuid, p_data jsonb, p_xml text, p_sha256 text, p_requires_confirmation boolean
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid;
  target_branch public.branch;
  existing public.purchase_invoice;
  result_id uuid;
  searched boolean;
  arrival text;
BEGIN
  PERFORM app.require_dfe_worker();
  SELECT c.economic_group_id INTO group_id FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = p_branch_id;
  target_branch := app.invoice_branch(group_id, p_data ->> 'destCnpj');
  searched := EXISTS (
    SELECT 1 FROM public.purchase_key_request r
     WHERE r.economic_group_id = group_id AND r.access_key = p_data ->> 'accessKey' AND r.status = 'pending' AND r.deleted_at IS NULL
  );
  arrival := CASE WHEN searched THEN 'key' ELSE 'download' END;
  SELECT * INTO existing FROM public.purchase_invoice i
   WHERE i.economic_group_id = group_id AND i.access_key = p_data ->> 'accessKey' AND i.deleted_at IS NULL;
  IF FOUND THEN
    result_id := existing.id;
    -- A nota já tinha entrado por outro caminho: a chegada pela Sefaz fica na auditoria.
    PERFORM app.record_invoice_arrival(existing.id, arrival);
    IF existing.confirmation <> 'confirmed' THEN
      IF existing.digest = p_data ->> 'digest' THEN
        UPDATE public.purchase_invoice
           SET confirmation = 'confirmed', confirmed_at = pg_catalog.clock_timestamp(), confirmation_message = NULL
         WHERE id = existing.id;
      ELSE
        UPDATE public.purchase_invoice
           SET confirmation = 'mismatch', confirmation_message = 'O XML importado é diferente do que a Sefaz autorizou.'
         WHERE id = existing.id;
      END IF;
    END IF;
  ELSE
    result_id := app.store_purchase_invoice(group_id, target_branch, p_data, p_xml, p_sha256, arrival, p_requires_confirmation);
  END IF;
  UPDATE public.purchase_invoice_summary SET invoice_id = result_id
   WHERE economic_group_id = group_id AND access_key = p_data ->> 'accessKey' AND deleted_at IS NULL
     AND purchase_invoice_summary.invoice_id IS NULL;
  UPDATE public.purchase_key_request
     SET status = 'done', invoice_id = result_id, finished_at = pg_catalog.clock_timestamp(), last_status = '138', message = NULL
   WHERE economic_group_id = group_id AND access_key = p_data ->> 'accessKey' AND status = 'pending' AND deleted_at IS NULL;
  RETURN result_id;
END;
$$;
