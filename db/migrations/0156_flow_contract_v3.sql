-- Up Migration

-- Contrato do Flow v3 (P3 da separação). A fila de avisos dos pedidos (channel_order_notice, 0155)
-- vai ao Flow pela rotina da API:
--   * andamento do pedido (em separação, pronto, cancelado pela loja);
--   * alteração para o cliente aceitar no app.
-- A resposta do cliente chega pelo webhook (order.change_answered) e cai em app.channel_answer_change.
-- Os avisos de um mesmo pedido saem na ordem em que entraram: o próximo espera o anterior.

-- Reserva um lote dos avisos na vez (só do Flow, de filial com chave e fora da pausa).
CREATE FUNCTION app.channel_notice_claim(p_limit integer) RETURNS TABLE (
  out_id uuid, out_branch_id uuid, out_key bytea, out_order_id text, out_kind text, out_payload jsonb, out_at timestamptz
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  RETURN QUERY
    WITH due AS (
      SELECT n.id FROM public.channel_order_notice n
        JOIN public.quote q ON q.id = n.quote_id
        JOIN public.branch_flow_key k ON k.branch_id = n.branch_id AND k.deleted_at IS NULL
       WHERE n.status = 'pending' AND n.deleted_at IS NULL AND n.next_attempt_at <= pg_catalog.now() AND q.source = 'flow'
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
         AND NOT EXISTS (
           SELECT 1 FROM public.channel_order_notice o
            WHERE o.quote_id = n.quote_id AND o.status = 'pending' AND o.deleted_at IS NULL
              AND (o.created_at, o.id) < (n.created_at, n.id)
         )
       ORDER BY n.next_attempt_at, n.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF n SKIP LOCKED
    ), claimed AS (
      UPDATE public.channel_order_notice n
         SET next_attempt_at = pg_catalog.now() + interval '5 minutes', attempts = n.attempts + 1
        FROM due WHERE n.id = due.id
      RETURNING n.id, n.branch_id, n.kind, n.payload, n.created_at
    )
    SELECT c.id, c.branch_id, k.encrypted_key, c.payload ->> 'order_id', c.kind, c.payload - 'source' - 'order_id', c.created_at
      FROM claimed c
      JOIN public.branch_flow_key k ON k.branch_id = c.branch_id AND k.deleted_at IS NULL
     ORDER BY c.id;
END;
$$;

-- Resultado do aviso, como nas entregas: ok marca enviado; retry espera (1, 5, 15 minutos e depois de
-- hora em hora) e, na 24ª, desiste; rejected desiste (o Flow recusou de vez); unauthorized pausa a
-- filial por 6 h sem gastar tentativa. Desistir marca como falhou, com o motivo, e a fila do pedido anda.
CREATE FUNCTION app.channel_notice_result(p_id uuid, p_outcome text, p_error text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  n public.channel_order_notice;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_outcome IS NULL OR p_outcome NOT IN ('ok', 'retry', 'rejected', 'unauthorized')
     OR p_error !~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response)$' THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Resultado do aviso do pedido.';
  END IF;
  SELECT x.* INTO n FROM public.channel_order_notice x WHERE x.id = p_id AND x.status = 'pending' AND x.deleted_at IS NULL FOR UPDATE;
  IF n.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('channel_order_notice %s.', p_id);
  END IF;
  IF p_outcome = 'ok' THEN
    UPDATE public.channel_order_notice SET status = 'sent', sent_at = pg_catalog.now(), last_error = NULL WHERE id = n.id;
  ELSIF p_outcome = 'rejected' OR (p_outcome = 'retry' AND n.attempts >= 24) THEN
    UPDATE public.channel_order_notice
       SET status = 'failed', last_error = CASE WHEN p_outcome = 'retry' THEN 'tentativas esgotadas' ELSE COALESCE(p_error, 'invalid_response') END
     WHERE id = n.id;
  ELSIF p_outcome = 'retry' THEN
    UPDATE public.channel_order_notice
       SET next_attempt_at = pg_catalog.now() + CASE n.attempts WHEN 1 THEN interval '1 minute' WHEN 2 THEN interval '5 minutes'
                                                                 WHEN 3 THEN interval '15 minutes' ELSE interval '1 hour' END,
           last_error = p_error
     WHERE id = n.id;
  ELSE
    UPDATE public.channel_order_notice
       SET attempts = GREATEST(n.attempts - 1, 0), next_attempt_at = pg_catalog.now(), last_error = p_error
     WHERE id = n.id;
    UPDATE public.branch_flow_key k SET refused_until = pg_catalog.now() + interval '6 hours'
     WHERE k.branch_id = n.branch_id AND k.deleted_at IS NULL;
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION app.channel_notice_claim(integer), app.channel_notice_result(uuid, text, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.channel_notice_claim(integer), app.channel_notice_result(uuid, text, text) TO farmaerp_app;
