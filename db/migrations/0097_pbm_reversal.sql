-- Up Migration

-- PBM, parte 3: autorização que ficou sem venda expira sozinha, e a venda com PBM cancelada ou
-- devolvida vira um estorno no programa. Uma rotina da central (a API, com app.worker = 'pbm')
-- expira, envia os estornos pendentes ao programa e registra o resultado. O banco cria o estorno
-- (por trigger) a partir do cancelamento da venda e de cada item devolvido.

-- Estorno no programa: o cancelamento da venda (tudo o que sobrou da autorização) ou a devolução
-- (o que voltou de cada item).
CREATE TABLE pbm_reversal (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  authorization_id uuid NOT NULL REFERENCES pbm_authorization (id),
  kind text NOT NULL CONSTRAINT pbm_reversal_kind_check CHECK (kind IN ('cancel', 'return')),
  sale_return_id uuid REFERENCES sale_return (id),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT pbm_reversal_status_check CHECK (status IN ('pending', 'done', 'failed')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT pbm_reversal_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT pbm_reversal_last_error_check CHECK (length(last_error) <= 300),
  done_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT pbm_reversal_return_check CHECK ((kind = 'return') = (sale_return_id IS NOT NULL)),
  CONSTRAINT pbm_reversal_done_check CHECK ((status = 'done') = (done_at IS NOT NULL))
);
CREATE INDEX pbm_reversal_economic_group_id_idx ON pbm_reversal (economic_group_id);
CREATE INDEX pbm_reversal_branch_id_idx ON pbm_reversal (branch_id);
CREATE INDEX pbm_reversal_authorization_id_idx ON pbm_reversal (authorization_id);
CREATE INDEX pbm_reversal_sale_return_id_idx ON pbm_reversal (sale_return_id);
CREATE INDEX pbm_reversal_pending_idx ON pbm_reversal (next_attempt_at) WHERE status = 'pending';
-- Um cancelamento por autorização; uma devolução por documento de devolução.
CREATE UNIQUE INDEX pbm_reversal_cancel_key ON pbm_reversal (authorization_id) WHERE kind = 'cancel' AND deleted_at IS NULL;
CREATE UNIQUE INDEX pbm_reversal_return_key ON pbm_reversal (authorization_id, sale_return_id) WHERE kind = 'return' AND deleted_at IS NULL;
CALL app.apply_table_standard('public.pbm_reversal');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON pbm_reversal
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'authorization_id', 'kind', 'sale_return_id');

-- Feito não volta; falho só volta para pendente (nova tentativa pedida na retaguarda, na parte de telas).
CREATE FUNCTION app.guard_pbm_reversal() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.status = 'done' AND (NEW.status, NEW.done_at) IS DISTINCT FROM (OLD.status, OLD.done_at) THEN
    RAISE EXCEPTION 'Este estorno do PBM já foi feito e não muda mais.'
      USING ERRCODE = 'FA816', DETAIL = pg_catalog.format('pbm_reversal %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_pbm_reversal BEFORE UPDATE ON pbm_reversal
  FOR EACH ROW EXECUTE FUNCTION app.guard_pbm_reversal();
CREATE POLICY pbm_reversal_select ON pbm_reversal FOR SELECT TO farmaerp_app
  USING (EXISTS (SELECT 1 FROM pbm_authorization a WHERE a.id = pbm_reversal.authorization_id));
CREATE VIEW v_pbm_reversal WITH (security_invoker = true) AS SELECT * FROM pbm_reversal WHERE deleted_at IS NULL;
GRANT SELECT ON pbm_reversal, v_pbm_reversal TO farmaerp_app;

CREATE TABLE pbm_reversal_item (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  reversal_id uuid NOT NULL REFERENCES pbm_reversal (id),
  product_id uuid NOT NULL REFERENCES product (id),
  quantity numeric(12,3) NOT NULL CONSTRAINT pbm_reversal_item_quantity_check CHECK (quantity > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX pbm_reversal_item_key ON pbm_reversal_item (reversal_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX pbm_reversal_item_economic_group_id_idx ON pbm_reversal_item (economic_group_id);
CREATE INDEX pbm_reversal_item_product_id_idx ON pbm_reversal_item (product_id);
CALL app.apply_table_standard('public.pbm_reversal_item');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON pbm_reversal_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'reversal_id', 'product_id', 'quantity');
CREATE POLICY pbm_reversal_item_select ON pbm_reversal_item FOR SELECT TO farmaerp_app
  USING (EXISTS (SELECT 1 FROM pbm_reversal r WHERE r.id = pbm_reversal_item.reversal_id));
CREATE VIEW v_pbm_reversal_item WITH (security_invoker = true) AS SELECT * FROM pbm_reversal_item WHERE deleted_at IS NULL;
GRANT SELECT ON pbm_reversal_item, v_pbm_reversal_item TO farmaerp_app;

-- Quanto de cada produto da autorização ainda não voltou (descontando os estornos não falhos).
CREATE FUNCTION app.pbm_open_quantity(p_authorization_id uuid, p_product_id uuid) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE((SELECT i.quantity FROM public.pbm_authorization_item i
                    WHERE i.authorization_id = p_authorization_id AND i.product_id = p_product_id AND i.deleted_at IS NULL), 0)
       - COALESCE((SELECT pg_catalog.sum(ri.quantity) FROM public.pbm_reversal_item ri
                     JOIN public.pbm_reversal r ON r.id = ri.reversal_id
                    WHERE r.authorization_id = p_authorization_id AND ri.product_id = p_product_id
                      AND r.status <> 'failed' AND r.deleted_at IS NULL AND ri.deleted_at IS NULL), 0)
$$;

-- Venda cancelada: estorno de tudo o que sobrou de cada autorização confirmada da venda.
CREATE FUNCTION app.pbm_reverse_canceled_sale() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_auth public.pbm_authorization;
  v_id uuid;
BEGIN
  FOR v_auth IN
    SELECT DISTINCT a.* FROM public.pbm_authorization a
      JOIN public.sale_item i ON i.pbm_authorization_id = a.id
     WHERE i.sale_id = NEW.id AND a.status = 'confirmed' AND a.sale_id = NEW.id AND a.deleted_at IS NULL
  LOOP
    INSERT INTO public.pbm_reversal (economic_group_id, branch_id, authorization_id, kind)
    VALUES (v_auth.economic_group_id, v_auth.branch_id, v_auth.id, 'cancel')
    ON CONFLICT (authorization_id) WHERE kind = 'cancel' AND deleted_at IS NULL DO NOTHING
    RETURNING id INTO v_id;
    CONTINUE WHEN v_id IS NULL;
    INSERT INTO public.pbm_reversal_item (economic_group_id, reversal_id, product_id, quantity)
    SELECT v_auth.economic_group_id, v_id, i.product_id, app.pbm_open_quantity(v_auth.id, i.product_id)
      FROM public.pbm_authorization_item i
     WHERE i.authorization_id = v_auth.id AND i.deleted_at IS NULL AND app.pbm_open_quantity(v_auth.id, i.product_id) > 0;
    -- Nada sobrou (tudo já voltou por devolução): não há o que estornar.
    IF NOT EXISTS (SELECT 1 FROM public.pbm_reversal_item ri WHERE ri.reversal_id = v_id) THEN
      UPDATE public.pbm_reversal r SET status = 'done', done_at = pg_catalog.now() WHERE r.id = v_id;
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;
CREATE TRIGGER pbm_reverse_canceled_sale AFTER UPDATE OF canceled_at ON sale
  FOR EACH ROW WHEN (OLD.canceled_at IS NULL AND NEW.canceled_at IS NOT NULL)
  EXECUTE FUNCTION app.pbm_reverse_canceled_sale();

-- Item devolvido com PBM: o que voltou entra no estorno da devolução (um por documento).
CREATE FUNCTION app.pbm_reverse_returned_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_item public.sale_item;
  v_auth public.pbm_authorization;
  v_id uuid;
  v_quantity numeric;
BEGIN
  SELECT * INTO v_item FROM public.sale_item i WHERE i.id = NEW.sale_item_id;
  IF v_item.pbm_authorization_id IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_auth FROM public.pbm_authorization a
   WHERE a.id = v_item.pbm_authorization_id AND a.status = 'confirmed' AND a.sale_id = v_item.sale_id AND a.deleted_at IS NULL;
  IF v_auth.id IS NULL THEN
    RETURN NULL;
  END IF;
  v_quantity := LEAST(NEW.quantity, app.pbm_open_quantity(v_auth.id, v_item.product_id));
  IF v_quantity <= 0 THEN
    RETURN NULL;
  END IF;
  SELECT r.id INTO v_id FROM public.pbm_reversal r
   WHERE r.authorization_id = v_auth.id AND r.sale_return_id = NEW.sale_return_id AND r.kind = 'return' AND r.deleted_at IS NULL;
  IF v_id IS NULL THEN
    INSERT INTO public.pbm_reversal (economic_group_id, branch_id, authorization_id, kind, sale_return_id)
    VALUES (v_auth.economic_group_id, v_auth.branch_id, v_auth.id, 'return', NEW.sale_return_id)
    RETURNING id INTO v_id;
  END IF;
  INSERT INTO public.pbm_reversal_item (economic_group_id, reversal_id, product_id, quantity)
  VALUES (v_auth.economic_group_id, v_id, v_item.product_id, v_quantity)
  ON CONFLICT (reversal_id, product_id) WHERE deleted_at IS NULL
  DO UPDATE SET quantity = public.pbm_reversal_item.quantity + EXCLUDED.quantity;
  RETURN NULL;
END;
$$;
CREATE TRIGGER pbm_reverse_returned_item AFTER INSERT ON sale_return_item
  FOR EACH ROW EXECUTE FUNCTION app.pbm_reverse_returned_item();

-- ===== Rotina da central =====

CREATE FUNCTION app.require_pbm_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'pbm' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina do PBM chamada fora dela.';
  END IF;
END;
$$;

-- Expira as autorizações vencidas sem venda (até p_limit por rodada) e devolve o que a API precisa
-- para avisar o programa.
CREATE FUNCTION app.pbm_expire_due(p_limit integer) RETURNS TABLE (
  id uuid, program_id uuid, branch_id uuid, external_id text, connector text, encrypted_credentials bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_pbm_worker();
  RETURN QUERY
    WITH due AS (
      SELECT a.id FROM public.pbm_authorization a
       WHERE a.status = 'authorized' AND a.expires_at < pg_catalog.now() AND a.deleted_at IS NULL
       ORDER BY a.expires_at
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
       FOR UPDATE SKIP LOCKED
    ), expired AS (
      UPDATE public.pbm_authorization a SET status = 'expired' FROM due WHERE a.id = due.id
      RETURNING a.id, a.program_id, a.branch_id, a.external_id
    )
    SELECT e.id, e.program_id, e.branch_id, e.external_id, p.connector, pb.encrypted_credentials
      FROM expired e
      JOIN public.pbm_program p ON p.id = e.program_id
      LEFT JOIN public.pbm_program_branch pb ON pb.program_id = e.program_id AND pb.branch_id = e.branch_id AND pb.deleted_at IS NULL;
END;
$$;

-- Estornos pendentes da vez (até p_limit), com os itens, o código no programa e os dados de acesso.
-- Cada um ganha mais uma tentativa e a próxima hora de tentar, para outra rodada não pegar junto.
CREATE FUNCTION app.pbm_claim_reversals(p_limit integer) RETURNS TABLE (
  id uuid, kind text, program_id uuid, branch_id uuid, external_id text, connector text, encrypted_credentials bytea, items jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_pbm_worker();
  RETURN QUERY
    WITH due AS (
      SELECT r.id FROM public.pbm_reversal r
       WHERE r.status = 'pending' AND r.next_attempt_at <= pg_catalog.now() AND r.deleted_at IS NULL
       ORDER BY r.next_attempt_at, r.id
       LIMIT LEAST(GREATEST(COALESCE(p_limit, 20), 1), 100)
       FOR UPDATE SKIP LOCKED
    ), claimed AS (
      UPDATE public.pbm_reversal r
         SET attempts = r.attempts + 1,
             next_attempt_at = pg_catalog.now() + pg_catalog.make_interval(mins => LEAST(5 * (r.attempts + 1), 120))
        FROM due WHERE r.id = due.id
      RETURNING r.id, r.kind, r.authorization_id
    )
    SELECT c.id, c.kind, a.program_id, a.branch_id, a.external_id, p.connector, pb.encrypted_credentials,
           (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('product_id', ri.product_id, 'quantity', ri.quantity) ORDER BY ri.product_id)
              FROM public.pbm_reversal_item ri WHERE ri.reversal_id = c.id AND ri.deleted_at IS NULL)
      FROM claimed c
      JOIN public.pbm_authorization a ON a.id = c.authorization_id
      JOIN public.pbm_program p ON p.id = a.program_id
      LEFT JOIN public.pbm_program_branch pb ON pb.program_id = a.program_id AND pb.branch_id = a.branch_id AND pb.deleted_at IS NULL;
END;
$$;

-- Resultado do envio. Feito: se nada mais sobrou da autorização, ela fica desfeita (estornada).
-- Falha: tenta de novo mais tarde; depois de 10 tentativas, fica falho (aparece na conferência).
CREATE FUNCTION app.pbm_reversal_result(p_id uuid, p_ok boolean, p_error text) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.pbm_reversal;
BEGIN
  PERFORM app.require_pbm_worker();
  SELECT * INTO v_row FROM public.pbm_reversal r WHERE r.id = p_id AND r.deleted_at IS NULL FOR UPDATE;
  IF v_row.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('pbm_reversal %s.', p_id);
  END IF;
  IF v_row.status <> 'pending' THEN
    RETURN v_row.status;
  END IF;
  IF NOT p_ok THEN
    UPDATE public.pbm_reversal r
       SET last_error = pg_catalog.left(NULLIF(pg_catalog.btrim(p_error), ''), 300),
           status = CASE WHEN r.attempts >= 10 THEN 'failed' ELSE 'pending' END
     WHERE r.id = v_row.id;
    RETURN CASE WHEN v_row.attempts >= 10 THEN 'failed' ELSE 'pending' END;
  END IF;
  UPDATE public.pbm_reversal r SET status = 'done', done_at = pg_catalog.now(), last_error = NULL WHERE r.id = v_row.id;
  -- Tudo da autorização já voltou ao programa: fica desfeita.
  IF NOT EXISTS (
    SELECT 1 FROM public.pbm_authorization_item i
     WHERE i.authorization_id = v_row.authorization_id AND i.deleted_at IS NULL
       AND i.quantity > COALESCE((SELECT pg_catalog.sum(ri.quantity) FROM public.pbm_reversal_item ri
                                    JOIN public.pbm_reversal r ON r.id = ri.reversal_id
                                   WHERE r.authorization_id = v_row.authorization_id AND r.status = 'done'
                                     AND ri.product_id = i.product_id AND ri.deleted_at IS NULL), 0)
  ) THEN
    UPDATE public.pbm_authorization a
       SET status = 'undone', undone_at = pg_catalog.now(),
           undo_reason = CASE v_row.kind WHEN 'cancel' THEN 'Venda cancelada: estorno no programa' ELSE 'Devolução: estorno no programa' END
     WHERE a.id = v_row.authorization_id AND a.status = 'confirmed';
  END IF;
  RETURN 'done';
END;
$$;

REVOKE ALL ON FUNCTION app.pbm_expire_due(integer), app.pbm_claim_reversals(integer), app.pbm_reversal_result(uuid, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pbm_expire_due(integer), app.pbm_claim_reversals(integer), app.pbm_reversal_result(uuid, boolean, text) TO farmaerp_app;

-- A conferência mostra os estornos de cada autorização.
CREATE OR REPLACE FUNCTION app.pbm_authorizations(p_from date, p_to date, p_branch_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', a.id, 'branch_name', b.name, 'terminal_name', t.name, 'program_name', p.name,
           'beneficiary', app.pbm_masked_document(a.beneficiary_document), 'external_id', a.external_id, 'status', a.status,
           'list_total', a.list_total, 'pbm_total', a.pbm_total, 'benefit', a.list_total - a.pbm_total,
           'authorized_at', a.authorized_at, 'expires_at', a.expires_at, 'confirmed_at', a.confirmed_at,
           'sale_id', a.sale_id, 'sale_number', s.number, 'undone_at', a.undone_at, 'undo_reason', a.undo_reason,
           -- Confirmada no programa, mas a venda ainda não chegou à central.
           'missing_sale', a.status = 'confirmed' AND s.id IS NULL,
           'items', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                              'product_name', pr.display_name, 'quantity', i.quantity, 'list_price', i.list_price, 'pbm_price', i.pbm_price)
                              ORDER BY pr.display_name, i.id)
                       FROM public.pbm_authorization_item i JOIN public.product pr ON pr.id = i.product_id
                      WHERE i.authorization_id = a.id AND i.deleted_at IS NULL),
           'reversals', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                              'kind', r.kind, 'status', r.status, 'attempts', r.attempts, 'last_error', r.last_error,
                              'done_at', r.done_at, 'return_code', sr.code) ORDER BY r.created_at, r.id)
                       FROM public.pbm_reversal r LEFT JOIN public.sale_return sr ON sr.id = r.sale_return_id
                      WHERE r.authorization_id = a.id AND r.deleted_at IS NULL), '[]'::jsonb))
           ORDER BY a.authorized_at DESC, a.id), '[]'::jsonb)
    FROM public.pbm_authorization a
    JOIN public.branch b ON b.id = a.branch_id
    JOIN public.terminal t ON t.id = a.terminal_id
    JOIN public.pbm_program p ON p.id = a.program_id
    LEFT JOIN public.sale s ON s.id = a.sale_id
   WHERE a.deleted_at IS NULL AND a.economic_group_id = app.current_user_group()
     AND a.branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('sales.view', a.branch_id)
     AND (p_branch_id IS NULL OR a.branch_id = p_branch_id)
     AND (p_from IS NULL OR a.authorized_at >= (p_from::timestamp AT TIME ZONE 'America/Sao_Paulo'))
     AND (p_to IS NULL OR a.authorized_at < ((p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo'))
$$;
