-- Up Migration

-- Atualização do Catálogo: todo dia só o produto com estoque; XML importado atualiza os produtos dele.
--   * A rotina do dia atualiza dados e tributação só dos vinculados com saldo em alguma filial (serviço
--     não tem estoque e continua todo dia). Os outros: pela tela, pela Plataforma ou por XML.
--   * Nota de compra (tela, e-mail, Sefaz) e item ligado depois: o produto entra na fila. Ao fim da
--     importação do histórico, entram os produtos importados que têm estoque.
--   * Produto que volta a ter estoque também entra na fila: o que mudou lá enquanto ele estava sem
--     saldo não se perde (a lista do dia responde "sem mudança" quando já foi lida).

CREATE TABLE catalog_refresh_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- purchase: nota de compra; import: importação do histórico; stock: voltou a ter estoque.
  reason text NOT NULL CONSTRAINT catalog_refresh_request_reason_check CHECK (reason IN ('purchase', 'import', 'stock')),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT catalog_refresh_request_status_check
    CHECK (status IN ('pending', 'ok', 'not_found', 'skipped')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT catalog_refresh_request_attempts_check CHECK (attempts >= 0),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  locked_until timestamptz,
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT catalog_refresh_request_finished_check CHECK ((status = 'pending') = (finished_at IS NULL))
);
CREATE INDEX catalog_refresh_request_product_idx ON catalog_refresh_request (product_id, created_at DESC);
CREATE INDEX catalog_refresh_request_economic_group_id_idx ON catalog_refresh_request (economic_group_id);
CREATE INDEX catalog_refresh_request_queue_idx ON catalog_refresh_request (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CALL app.apply_table_standard('public.catalog_refresh_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON catalog_refresh_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'product_id', 'reason', 'deleted_at');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY catalog_refresh_request_select ON catalog_refresh_request FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_catalog_refresh_request WITH (security_invoker = true) AS SELECT * FROM catalog_refresh_request WHERE deleted_at IS NULL;
GRANT SELECT ON catalog_refresh_request, v_catalog_refresh_request TO farmaerp_app;

-- Saldo maior que zero em pelo menos uma filial (somando os lotes).
CREATE FUNCTION app.product_in_stock(p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.stock_balance s
     WHERE s.product_id = p_product_id AND s.deleted_at IS NULL
     GROUP BY s.branch_id HAVING SUM(s.quantity) > 0)
$$;

-- Põe o produto na fila. Só o que segue o Catálogo (bloqueado e desvinculado usam cópia) e sem pedido
-- esperando. Nota: no máximo uma atualização por dia de cada produto. Volta ao estoque sempre entra.
CREATE FUNCTION app.catalog_refresh_enqueue(p_product_id uuid, p_reason text) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.catalog_refresh_request (economic_group_id, product_id, reason)
  SELECT p.economic_group_id, p.id, p_reason
    FROM public.product p
    JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.deleted_at IS NULL
     AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
   WHERE p.id = p_product_id AND p.deleted_at IS NULL
     AND NOT EXISTS (
       SELECT 1 FROM public.catalog_refresh_request r
        WHERE r.product_id = p.id AND r.deleted_at IS NULL
          AND ((r.status = 'pending' AND (r.locked_until IS NULL OR r.locked_until < pg_catalog.now()))
               OR (p_reason <> 'stock' AND r.status = 'ok' AND r.finished_at > pg_catalog.now() - interval '23 hours')))
$$;

CREATE FUNCTION app.catalog_refresh_on_purchase_item() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.catalog_refresh_enqueue(NEW.product_id, 'purchase');
  RETURN NULL;
END;
$$;
CREATE TRIGGER catalog_refresh_insert AFTER INSERT ON purchase_invoice_item
  FOR EACH ROW WHEN (NEW.product_id IS NOT NULL) EXECUTE FUNCTION app.catalog_refresh_on_purchase_item();
CREATE TRIGGER catalog_refresh_link AFTER UPDATE OF product_id ON purchase_invoice_item
  FOR EACH ROW WHEN (NEW.product_id IS NOT NULL AND NEW.product_id IS DISTINCT FROM OLD.product_id)
  EXECUTE FUNCTION app.catalog_refresh_on_purchase_item();

-- Só aumento de saldo chega aqui: a venda não passa por esta conta.
CREATE FUNCTION app.catalog_refresh_on_stock() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  added numeric := NEW.quantity - CASE WHEN TG_OP = 'UPDATE' THEN OLD.quantity ELSE 0 END;
  here numeric;
BEGIN
  SELECT SUM(s.quantity) INTO here FROM public.stock_balance s
   WHERE s.product_id = NEW.product_id AND s.branch_id = NEW.branch_id AND s.deleted_at IS NULL;
  -- Estava sem saldo aqui e em todas as outras filiais, e agora tem.
  IF here > 0 AND here - added <= 0 AND NOT EXISTS (
       SELECT 1 FROM public.stock_balance s
        WHERE s.product_id = NEW.product_id AND s.branch_id <> NEW.branch_id AND s.deleted_at IS NULL
        GROUP BY s.branch_id HAVING SUM(s.quantity) > 0) THEN
    PERFORM app.catalog_refresh_enqueue(NEW.product_id, 'stock');
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER catalog_refresh_stock_insert AFTER INSERT ON stock_balance
  FOR EACH ROW WHEN (NEW.quantity > 0) EXECUTE FUNCTION app.catalog_refresh_on_stock();
CREATE TRIGGER catalog_refresh_stock_update AFTER UPDATE OF quantity ON stock_balance
  FOR EACH ROW WHEN (NEW.quantity > OLD.quantity) EXECUTE FUNCTION app.catalog_refresh_on_stock();

CREATE FUNCTION app.catalog_refresh_on_import() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.catalog_refresh_enqueue(x.product_id, 'import')
    FROM (
      SELECT i.product_id FROM public.imported_sale s JOIN public.imported_sale_item i ON i.imported_sale_id = s.id
       WHERE s.import_id = NEW.id
      UNION
      SELECT i.product_id FROM public.imported_stock_note n JOIN public.imported_stock_note_item i ON i.note_id = n.id
       WHERE n.import_id = NEW.id
    ) x
   WHERE app.product_in_stock(x.product_id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER catalog_refresh_import AFTER UPDATE OF status ON document_import
  FOR EACH ROW WHEN (NEW.status = 'done' AND OLD.status <> 'done') EXECUTE FUNCTION app.catalog_refresh_on_import();

-- Reserva os pedidos que já podem ser feitos, com a chave da filial mais antiga do grupo que tem chave.
-- Grupo sem chave espera. Enquanto o grupo importa o histórico, os dele esperam o fim, para ir tudo
-- de uma vez. Produto que deixou de seguir o Catálogo sai da fila.
CREATE FUNCTION app.catalog_refresh_claim(p_limit integer DEFAULT 1000) RETURNS TABLE (
  request_id uuid, source_key text, external_hash text, branch_id uuid, encrypted_key bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_catalog_worker();
  UPDATE public.catalog_refresh_request r SET status = 'skipped', finished_at = pg_catalog.now(), locked_until = NULL
   WHERE r.status = 'pending' AND r.deleted_at IS NULL
     AND (r.locked_until IS NULL OR r.locked_until < pg_catalog.now())
     AND NOT EXISTS (
       SELECT 1 FROM public.product p JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.deleted_at IS NULL
        WHERE p.id = r.product_id AND p.deleted_at IS NULL AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%');
  RETURN QUERY
    WITH picked AS (
      SELECT r.id, cp.source_key AS item_key, cp.external_hash AS item_hash, k.key_branch, k.key_value
        FROM public.catalog_refresh_request r
        JOIN public.product p ON p.id = r.product_id
        JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
        CROSS JOIN LATERAL (
          SELECT b.id AS key_branch, bk.encrypted_key AS key_value
            FROM public.company c
            JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
            JOIN public.branch_catalog_key bk ON bk.branch_id = b.id AND bk.deleted_at IS NULL
           WHERE c.economic_group_id = r.economic_group_id AND c.deleted_at IS NULL
           ORDER BY b.created_at, b.id LIMIT 1
        ) k
       WHERE r.status = 'pending' AND r.deleted_at IS NULL AND r.next_attempt_at <= pg_catalog.now()
         AND (r.locked_until IS NULL OR r.locked_until < pg_catalog.now())
         AND NOT EXISTS (
           SELECT 1 FROM public.document_import d
            WHERE d.economic_group_id = r.economic_group_id AND d.status = 'processing' AND d.deleted_at IS NULL
              AND d.locked_until > pg_catalog.now())
       ORDER BY r.next_attempt_at, r.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 1000), 5000))
       FOR UPDATE OF r SKIP LOCKED
    ), locked AS (
      UPDATE public.catalog_refresh_request r
         SET locked_until = pg_catalog.now() + interval '15 minutes', attempts = r.attempts + 1
        FROM picked WHERE r.id = picked.id
      RETURNING r.id
    )
    SELECT picked.id, picked.item_key, picked.item_hash, picked.key_branch, picked.key_value
      FROM picked JOIN locked ON locked.id = picked.id;
END;
$$;

-- Resultado dos pedidos: ok (a tributação com mais de um dia, nos estados e municípios do grupo, é
-- buscada de novo), not_found (saiu do Catálogo) ou failed (tenta de novo, cada vez mais espaçado até 6 h).
CREATE FUNCTION app.catalog_refresh_finish(p_request_ids uuid[], p_result text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_catalog_worker();
  IF p_result IS NULL OR p_result NOT IN ('ok', 'not_found', 'failed') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Resultado da atualização.';
  END IF;
  IF p_result = 'failed' THEN
    UPDATE public.catalog_refresh_request r
       SET locked_until = NULL,
           next_attempt_at = pg_catalog.now() + LEAST(interval '6 hours', interval '5 minutes' * pg_catalog.power(2, LEAST(r.attempts, 10)))
     WHERE r.id = ANY (p_request_ids) AND r.status = 'pending';
    RETURN;
  END IF;
  IF p_result = 'ok' THEN
    UPDATE public.catalog_tax_fetch f SET item_hash = NULL
      FROM public.catalog_refresh_request r
      JOIN public.product p ON p.id = r.product_id
     WHERE r.id = ANY (p_request_ids) AND r.status = 'pending'
       AND f.catalog_product_id = p.catalog_product_id AND f.deleted_at IS NULL
       AND f.fetched_at < pg_catalog.now() - interval '23 hours'
       AND EXISTS (SELECT 1 FROM public.company c JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
                    WHERE c.economic_group_id = r.economic_group_id AND c.deleted_at IS NULL AND b.state = f.state);
    UPDATE public.catalog_service_tax s SET item_hash = NULL
      FROM public.catalog_refresh_request r
      JOIN public.product p ON p.id = r.product_id
     WHERE r.id = ANY (p_request_ids) AND r.status = 'pending'
       AND s.catalog_product_id = p.catalog_product_id AND s.deleted_at IS NULL
       AND s.fetched_at < pg_catalog.now() - interval '23 hours'
       AND EXISTS (SELECT 1 FROM public.company c JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
                    WHERE c.economic_group_id = r.economic_group_id AND c.deleted_at IS NULL AND b.city_code = s.city_code);
  END IF;
  UPDATE public.catalog_refresh_request r
     SET status = p_result, finished_at = pg_catalog.now(), locked_until = NULL
   WHERE r.id = ANY (p_request_ids) AND r.status = 'pending';
END;
$$;

-- "Atualizar agora" da Plataforma: a tributação de todos os vinculados, com ou sem estoque, volta à fila.
CREATE FUNCTION app.catalog_refresh_all_taxes() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  UPDATE public.catalog_tax_fetch f SET item_hash = NULL
   WHERE f.deleted_at IS NULL AND f.item_hash IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.product p JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                  WHERE cp.id = f.catalog_product_id AND p.deleted_at IS NULL AND cp.source_key LIKE 'catalogo:%');
  UPDATE public.catalog_service_tax s SET item_hash = NULL
   WHERE s.deleted_at IS NULL AND s.item_hash IS NOT NULL
     AND EXISTS (SELECT 1 FROM public.product p JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                  WHERE cp.id = s.catalog_product_id AND p.deleted_at IS NULL AND cp.source_key LIKE 'catalogo:%');
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_sync_start(p_trigger text, p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  run_id uuid;
BEGIN
  PERFORM app.require_catalog_worker();
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('catalog_sync'));
  -- Cópia que ficou pela metade (a API caiu no meio) vira falha.
  UPDATE public.catalog_sync_run SET status = 'failed', finished_at = pg_catalog.now(), message = 'Interrompida.'
   WHERE status = 'running' AND started_at < pg_catalog.now() - interval '30 minutes';
  IF EXISTS (SELECT 1 FROM public.catalog_sync_run WHERE status = 'running') THEN
    RETURN NULL;
  END IF;
  -- Uma vez ao dia: a rotina confere de hora em hora, mas só busca a lista 23 horas depois da última.
  IF p_trigger = 'schedule' AND EXISTS (
    SELECT 1 FROM public.catalog_sync_run r
     WHERE r.status IN ('updated', 'unchanged') AND r.started_at > pg_catalog.now() - interval '23 hours'
  ) THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'A ligação com o Catálogo não está configurada.' USING ERRCODE = 'FA228', DETAIL = 'Filial sem chave do Catálogo.';
  END IF;
  INSERT INTO public.catalog_sync_run (trigger, branch_id) VALUES (p_trigger, p_branch_id) RETURNING id INTO run_id;
  RETURN pg_catalog.jsonb_build_object(
    'runId', run_id,
    -- A rodada do dia pula o produto sem estoque: a manual, que atualiza todos, só aceita "sem mudança"
    -- em relação à manual anterior.
    'etag', (SELECT r.etag FROM public.catalog_sync_run r WHERE r.status IN ('updated', 'unchanged') AND r.etag IS NOT NULL
                AND (p_trigger = 'schedule' OR r.trigger = 'manual')
              ORDER BY r.started_at DESC LIMIT 1),
    -- Impressão digital dos itens a atualizar (o resto da lista é descartado): na manual, todos os
    -- guardados; na do dia, só os vinculados a produto com estoque ou a serviço.
    'hashes', COALESCE((
      SELECT pg_catalog.jsonb_object_agg(cp.source_key, cp.external_hash) FROM public.catalog_product cp
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
         AND (p_trigger = 'manual' OR EXISTS (
           SELECT 1 FROM public.product p
            WHERE p.catalog_product_id = cp.id AND p.deleted_at IS NULL
              AND (cp.tax_type = 'service' OR p.kind = 'service' OR app.product_in_stock(p.id))))
    ), '{}'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.catalog_tax_due(p_limit integer DEFAULT 200) RETURNS TABLE (
  catalog_product_id uuid, external_id text, state text, branch_id uuid, encrypted_key bytea, item_hash text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_catalog_worker();
  RETURN QUERY
    WITH pairs AS (
      SELECT DISTINCT ON (cp.id, b.state)
             cp.id AS item_id, pg_catalog.substr(cp.source_key, 10) AS external, b.state::text AS uf, b.id AS key_branch,
             k.encrypted_key AS key_value, cp.external_hash AS hash,
             EXISTS (SELECT 1 FROM public.product q
                      WHERE q.catalog_product_id = cp.id AND q.economic_group_id = p.economic_group_id
                        AND q.deleted_at IS NULL AND app.product_in_stock(q.id)) AS stocked
        FROM public.catalog_product cp
        JOIN public.product p ON p.catalog_product_id = cp.id AND p.deleted_at IS NULL
        JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
        JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL AND b.state IS NOT NULL
        JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
         AND NOT cp.external_pending
         -- Serviço não tem regra de ICMS por estado: a tributação dele vem por município.
         AND cp.tax_type IS DISTINCT FROM 'service'
       -- A tributação do estado é uma só para todos: de preferência a chave de um grupo com estoque.
       ORDER BY cp.id, b.state, stocked DESC, b.created_at, b.id
    )
    SELECT pairs.item_id, pairs.external, pairs.uf, pairs.key_branch, pairs.key_value, pairs.hash
      FROM pairs
      LEFT JOIN public.catalog_tax_fetch f ON f.catalog_product_id = pairs.item_id AND f.state = pairs.uf AND f.deleted_at IS NULL
     WHERE f.id IS NULL OR f.item_hash IS DISTINCT FROM pairs.hash
        -- Renovação do dia só com estoque; sem ele, só a busca que falhou tenta de novo.
        OR (f.fetched_at < pg_catalog.now() - interval '23 hours' AND (pairs.stocked OR f.status = 'failed'))
     ORDER BY f.fetched_at NULLS FIRST, pairs.item_id, pairs.uf
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 200), 1000));
END;
$$;

REVOKE ALL ON FUNCTION app.product_in_stock(uuid), app.catalog_refresh_enqueue(uuid, text), app.catalog_refresh_on_purchase_item(),
  app.catalog_refresh_on_stock(), app.catalog_refresh_on_import(), app.catalog_refresh_claim(integer),
  app.catalog_refresh_finish(uuid[], text), app.catalog_refresh_all_taxes() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_refresh_claim(integer), app.catalog_refresh_finish(uuid[], text),
  app.catalog_refresh_all_taxes() TO farmaerp_app;
