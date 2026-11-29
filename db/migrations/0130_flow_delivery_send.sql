-- Up Migration

-- Etapa 9 (9F-3a): as entregas do balcão vão para o Flow (contrato em docs/flow-api.md).
--   * Cada filial tem a própria chave do Flow (flw_...), cifrada pela API como a do Catálogo;
--     quem cadastra é quem tem a permissão nova flow.manage (só o Administrador, de início).
--   * A rotina da API (app.worker = 'flow') pega um lote da fila com uma reserva de 5 minutos, chama
--     o Flow fora de qualquer transação e grava o resultado. Entrega reservada e não respondida volta
--     para a fila quando a reserva vence.
--   * Falha passageira tenta de novo (1, 2, 5, 15, 30 minutos e depois de hora em hora); na 48ª
--     tentativa a entrega fica recusada. Chave recusada pelo Flow (401/403) para a filial por 6 h
--     sem gastar tentativa.
--   * Venda cancelada depois do envio: a entrega passa a "cancelar no Flow" e a rotina avisa. Venda
--     cancelada enquanto o envio estava no ar: quando o Flow responde, o aviso de cancelamento entra
--     na fila.
--   * Fila antiga: entregas de mais de 24 h antes da primeira chave da filial não vão; ficam
--     recusadas com o motivo "fila antiga".

INSERT INTO permission (code, module, name) VALUES ('flow.manage', 'Administração', 'Configurar a integração com o Flow');

-- Chave da filial no Flow, cifrada pela API (AES-GCM com a FISCAL_ENCRYPTION_KEY). Só o começo fica
-- aberto, para a tela mostrar qual chave está cadastrada.
CREATE TABLE branch_flow_key (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  encrypted_key bytea NOT NULL CONSTRAINT branch_flow_key_encrypted_check CHECK (octet_length(encrypted_key) BETWEEN 30 AND 1024),
  key_prefix text NOT NULL CONSTRAINT branch_flow_key_prefix_check CHECK (key_prefix ~ '^flw_[A-Za-z0-9_-]{1,8}$'),
  -- O Flow recusou a chave (401/403): a filial não chama o Flow até esta hora (ou até trocarem a chave).
  refused_until timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX branch_flow_key_branch_key ON branch_flow_key (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX branch_flow_key_economic_group_id_idx ON branch_flow_key (economic_group_id);
CREATE INDEX branch_flow_key_first_idx ON branch_flow_key (branch_id, created_at);
CALL app.apply_table_standard('public.branch_flow_key');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_flow_key
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'encrypted_key', 'key_prefix');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY branch_flow_key_select ON branch_flow_key FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_branch_flow_key WITH (security_invoker = true) AS SELECT * FROM branch_flow_key WHERE deleted_at IS NULL;
GRANT SELECT ON branch_flow_key, v_branch_flow_key TO farmaerp_app;

-- Entrega: situações do cancelamento no Flow e a reserva da rotina.
--   cancel_pending: a venda foi cancelada depois do envio, falta avisar o Flow;
--   cancel_sent: o Flow cancelou a entrega; cancel_failed: o Flow não cancelou (já entregue, por exemplo).
ALTER TABLE sale_delivery DROP CONSTRAINT sale_delivery_status_check;
ALTER TABLE sale_delivery ADD CONSTRAINT sale_delivery_status_check
  CHECK (status IN ('pending', 'sent', 'failed', 'cancelled', 'cancel_pending', 'cancel_sent', 'cancel_failed'));
ALTER TABLE sale_delivery DROP CONSTRAINT sale_delivery_sent_check;
ALTER TABLE sale_delivery ADD CONSTRAINT sale_delivery_sent_check CHECK (
  (status IN ('sent', 'cancel_pending', 'cancel_sent', 'cancel_failed')) = (sent_at IS NOT NULL AND external_id IS NOT NULL));
ALTER TABLE sale_delivery ADD COLUMN locked_until timestamptz;
DROP INDEX sale_delivery_pending_idx;
CREATE INDEX sale_delivery_queue_idx ON sale_delivery (next_attempt_at)
  WHERE status IN ('pending', 'cancel_pending') AND deleted_at IS NULL;
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

-- Venda cancelada: a entrega que ainda não foi cancela junto; a que já está no Flow passa a
-- "cancelar no Flow".
CREATE OR REPLACE FUNCTION app.cancel_sale_delivery() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.sale_delivery d
     SET status = CASE WHEN d.status = 'sent' THEN 'cancel_pending' ELSE 'cancelled' END,
         attempts = CASE WHEN d.status = 'sent' THEN 0 ELSE d.attempts END,
         next_attempt_at = CASE WHEN d.status = 'sent' THEN pg_catalog.now() ELSE d.next_attempt_at END
   WHERE d.sale_id = NEW.id AND d.status IN ('pending', 'failed', 'sent') AND d.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

-- ===== Chave do Flow por filial =====

CREATE FUNCTION app.set_branch_flow_key(p_branch_id uuid, p_encrypted bytea, p_prefix text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('flow.manage', p_branch_id);
BEGIN
  UPDATE public.branch_flow_key k SET deleted_at = pg_catalog.clock_timestamp()
   WHERE k.branch_id = target.id AND k.deleted_at IS NULL;
  INSERT INTO public.branch_flow_key (economic_group_id, branch_id, encrypted_key, key_prefix)
  VALUES (app.current_user_group(), target.id, p_encrypted, p_prefix);
END;
$$;

CREATE FUNCTION app.clear_branch_flow_key(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('flow.manage', p_branch_id);
BEGIN
  UPDATE public.branch_flow_key k SET deleted_at = pg_catalog.clock_timestamp()
   WHERE k.branch_id = target.id AND k.deleted_at IS NULL;
END;
$$;

-- Filiais em que o usuário configura o Flow: a chave (só o começo), se o Flow a recusou e a fila.
CREATE FUNCTION app.branch_flow_keys() RETURNS TABLE (
  branch_id uuid, branch_name text, company_name text, key_prefix text, key_updated_at timestamptz,
  refused_until timestamptz, waiting integer, failed integer
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(c.trade_name, c.legal_name), k.key_prefix, k.created_at,
         CASE WHEN k.refused_until > pg_catalog.now() THEN k.refused_until END,
         (SELECT pg_catalog.count(*)::integer FROM public.sale_delivery d
           WHERE d.branch_id = b.id AND d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.sale_delivery d
           WHERE d.branch_id = b.id AND d.status IN ('failed', 'cancel_failed') AND d.deleted_at IS NULL)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
    LEFT JOIN public.branch_flow_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
   -- A permissão já é só da filial do grupo do usuário.
   WHERE b.deleted_at IS NULL AND app.has_permission('flow.manage', b.id)
   ORDER BY COALESCE(c.trade_name, c.legal_name), b.name, b.id
$$;

-- ===== Fila de envio (só a rotina) =====

-- Reserva um lote da fila: entregas a criar e cancelamentos a avisar, de filiais com chave aceita.
-- Antes, fecha o que não vai mais: a fila antiga e a entrega cuja reserva venceu depois da última
-- tentativa. Devolve, para cada uma, a chave cifrada da filial e o que mandar ao Flow.
CREATE FUNCTION app.flow_delivery_claim(p_limit integer) RETURNS TABLE (
  out_id uuid, out_branch_id uuid, out_action text, out_key bytea, out_external_id text, out_payload jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  UPDATE public.sale_delivery d SET status = 'failed', last_error = 'fila antiga'
   WHERE d.status = 'pending' AND d.deleted_at IS NULL
     AND d.created_at < (SELECT pg_catalog.min(k.created_at) FROM public.branch_flow_key k WHERE k.branch_id = d.branch_id)
                        - interval '24 hours';
  UPDATE public.sale_delivery d
     SET status = CASE WHEN d.status = 'pending' THEN 'failed' ELSE 'cancel_failed' END,
         last_error = 'tentativas esgotadas', locked_until = NULL
   WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.attempts >= 48
     AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now());
  RETURN QUERY
    WITH due AS (
      SELECT d.id FROM public.sale_delivery d
        JOIN public.branch_flow_key k ON k.branch_id = d.branch_id AND k.deleted_at IS NULL
       WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.next_attempt_at <= pg_catalog.now()
         AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now())
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
       ORDER BY d.next_attempt_at, d.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF d SKIP LOCKED
    ), claimed AS (
      UPDATE public.sale_delivery d SET locked_until = pg_catalog.now() + interval '5 minutes', attempts = d.attempts + 1
        FROM due WHERE d.id = due.id
      RETURNING d.*
    )
    SELECT c.id, c.branch_id, CASE WHEN c.status = 'pending' THEN 'create' ELSE 'cancel' END, k.encrypted_key, c.external_id,
           CASE WHEN c.status = 'pending' THEN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
             'id', c.id,
             'sale', pg_catalog.jsonb_build_object(
               'code', s.code, 'sold_at', s.sold_at, 'total', s.total::text,
               'items', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'description', p.display_name, 'quantity', pg_catalog.trim_scale(i.quantity)::text) ORDER BY i.line)
                   FROM public.sale_item i JOIN public.product p ON p.id = i.product_id
                  WHERE i.sale_id = s.id AND i.deleted_at IS NULL), '[]'::jsonb)),
             'recipient', pg_catalog.jsonb_build_object('name', c.contact_name, 'phone', c.phone),
             'address', c.address, 'note', c.note, 'paid', true, 'amount_to_collect', '0.00'))
           ELSE pg_catalog.jsonb_build_object('reason', 'sale_cancelled') END
      FROM claimed c
      JOIN public.branch_flow_key k ON k.branch_id = c.branch_id AND k.deleted_at IS NULL
      JOIN public.sale s ON s.id = c.sale_id
     ORDER BY c.next_attempt_at, c.id;
END;
$$;

-- Resultado da chamada ao Flow:
--   ok: criou (com o número da entrega no Flow) ou cancelou;
--   retry: falha passageira, tenta de novo mais tarde (na 48ª tentativa, fica recusada);
--   rejected: recusa definitiva, guarda o motivo curto (status HTTP e código);
--   unauthorized: o Flow recusou a chave; a filial para por 6 h e a tentativa não conta.
CREATE FUNCTION app.flow_delivery_result(p_id uuid, p_action text, p_outcome text, p_external_id text, p_error text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d public.sale_delivery;
  wait interval;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_action IS NULL OR p_action NOT IN ('create', 'cancel')
     OR p_outcome IS NULL OR p_outcome NOT IN ('ok', 'retry', 'rejected', 'unauthorized')
     OR (p_action = 'create' AND p_outcome = 'ok'
         AND (p_external_id IS NULL OR pg_catalog.length(p_external_id) NOT BETWEEN 1 AND 100 OR p_external_id ~ '[[:cntrl:]]'))
     OR (p_error IS NOT NULL AND p_error !~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response)$') THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Resultado do envio da entrega.';
  END IF;
  SELECT * INTO d FROM public.sale_delivery x WHERE x.id = p_id AND x.deleted_at IS NULL FOR UPDATE;
  IF d.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale_delivery %s.', p_id);
  END IF;

  -- Cancelada enquanto o envio estava no ar e o Flow criou: avisa o cancelamento.
  IF p_action = 'create' AND d.status = 'cancelled' AND p_outcome = 'ok' THEN
    UPDATE public.sale_delivery x
       SET status = 'cancel_pending', external_id = p_external_id, sent_at = pg_catalog.now(), attempts = 0,
           next_attempt_at = pg_catalog.now(), locked_until = NULL, last_error = NULL
     WHERE x.id = d.id;
    RETURN;
  END IF;
  -- A entrega mudou por outro caminho: só solta a reserva.
  IF (p_action = 'create' AND d.status <> 'pending') OR (p_action = 'cancel' AND d.status <> 'cancel_pending') THEN
    UPDATE public.sale_delivery x SET locked_until = NULL WHERE x.id = d.id;
    RETURN;
  END IF;

  IF p_outcome = 'ok' THEN
    UPDATE public.sale_delivery x
       SET status = CASE WHEN p_action = 'create' THEN 'sent' ELSE 'cancel_sent' END,
           external_id = CASE WHEN p_action = 'create' THEN p_external_id ELSE x.external_id END,
           sent_at = CASE WHEN p_action = 'create' THEN pg_catalog.now() ELSE x.sent_at END,
           locked_until = NULL, last_error = NULL
     WHERE x.id = d.id;
  ELSIF p_outcome = 'rejected' OR (p_outcome = 'retry' AND d.attempts >= 48) THEN
    UPDATE public.sale_delivery x
       SET status = CASE WHEN p_action = 'create' THEN 'failed' ELSE 'cancel_failed' END,
           locked_until = NULL, last_error = COALESCE(p_error, 'invalid_response')
     WHERE x.id = d.id;
  ELSIF p_outcome = 'retry' THEN
    wait := CASE d.attempts WHEN 1 THEN interval '1 minute' WHEN 2 THEN interval '2 minutes' WHEN 3 THEN interval '5 minutes'
                            WHEN 4 THEN interval '15 minutes' WHEN 5 THEN interval '30 minutes' ELSE interval '1 hour' END;
    UPDATE public.sale_delivery x
       SET next_attempt_at = pg_catalog.now() + wait, locked_until = NULL, last_error = p_error
     WHERE x.id = d.id;
  ELSE
    UPDATE public.sale_delivery x
       SET attempts = GREATEST(x.attempts - 1, 0), locked_until = NULL, last_error = p_error
     WHERE x.id = d.id;
    UPDATE public.branch_flow_key k SET refused_until = pg_catalog.now() + interval '6 hours'
     WHERE k.branch_id = d.branch_id AND k.deleted_at IS NULL;
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION app.set_branch_flow_key(uuid, bytea, text), app.clear_branch_flow_key(uuid), app.branch_flow_keys(),
  app.flow_delivery_claim(integer), app.flow_delivery_result(uuid, text, text, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_branch_flow_key(uuid, bytea, text), app.clear_branch_flow_key(uuid), app.branch_flow_keys(),
  app.flow_delivery_claim(integer), app.flow_delivery_result(uuid, text, text, text, text) TO farmaerp_app;
