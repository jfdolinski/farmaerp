-- Up Migration

-- Recebimento de notas na loja (Suri Equipe).
--   Quando a mercadoria chega, o recebedor lê no app o código de barras do DANFE (a chave de
--   acesso) de cada nota do entregador e, no fim, informa quantos volumes recebeu. O registro
--   guarda a filial, quem recebeu, a hora, os volumes e as notas.
--   A chave traz o CNPJ de quem emitiu, não o da loja. Por isso a conferência do destinatário é
--   feita pela nota que o sistema já tem (XML ou resumo da Sefaz): nota de outra filial ou
--   cancelada pelo fornecedor é recusada. Nota que o sistema ainda não conhece é recebida e a
--   busca pela chave na Sefaz começa sozinha; a entrada mostra o recebimento quando o XML chegar.
--   O recebimento é imutável e cada nota é recebida uma vez só na rede.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.receive', 'Compras', 'Registrar o recebimento das notas na loja pelo Suri Equipe');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL AND p.code = 'purchases.receive'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também recebe (a função é a mesma de antes, com purchases.receive).
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  manager_id uuid;
BEGIN
  INSERT INTO public.role (economic_group_id, name, description, system_key)
  VALUES (p_group_id, 'Administrador', 'Acesso total. Não pode ser alterado.', 'administrator');

  INSERT INTO public.role (economic_group_id, name, description)
  VALUES (p_group_id, 'Gerente', 'Urgências da loja: terminais e senhas temporárias.')
  RETURNING id INTO manager_id;

  INSERT INTO public.role (economic_group_id, name, description) VALUES
    (p_group_id, 'Farmacêutico', 'Libera a venda de controlados no PDV e confere o SNGPC.'),
    (p_group_id, 'Operador de caixa', 'Abre o caixa, vende e orça no PDV.'),
    (p_group_id, 'Balconista', 'Monta orçamentos no PDV para o caixa fechar a venda.');

  -- A liberação do custo e o desconto acima do produto ficam só com o Administrador.
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT manager_id, p.id
    FROM public.permission p
   WHERE p.code IN (
     'users.view', 'users.reset_password', 'terminals.view', 'terminals.request', 'terminals.block',
     'products.view', 'stock.view', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive',
     'purchases.post', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

CREATE TABLE goods_receipt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  received_by uuid NOT NULL REFERENCES user_account (id),
  received_at timestamptz NOT NULL DEFAULT now(),
  volumes integer NOT NULL CONSTRAINT goods_receipt_volumes_check CHECK (volumes BETWEEN 1 AND 9999),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX goods_receipt_economic_group_id_idx ON goods_receipt (economic_group_id);
CREATE INDEX goods_receipt_branch_id_idx ON goods_receipt (branch_id, received_at DESC);
CREATE INDEX goods_receipt_received_by_idx ON goods_receipt (received_by, received_at DESC);
CALL app.apply_table_standard('public.goods_receipt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON goods_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'received_by', 'received_at', 'volumes', 'deleted_at'
  );
CREATE POLICY goods_receipt_select ON goods_receipt FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_goods_receipt WITH (security_invoker = true) AS SELECT * FROM goods_receipt WHERE deleted_at IS NULL;
GRANT SELECT ON goods_receipt, v_goods_receipt TO farmaerp_app;

CREATE TABLE goods_receipt_invoice (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  receipt_id uuid NOT NULL REFERENCES goods_receipt (id),
  access_key text NOT NULL CONSTRAINT goods_receipt_invoice_access_key_check CHECK (
    app.is_valid_access_key(access_key) AND pg_catalog.substr(access_key, 21, 2) = '55'
  ),
  -- A nota (XML ou resumo) já estava no sistema na hora do recebimento.
  known boolean NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
-- Cada nota é recebida uma vez só na rede.
CREATE UNIQUE INDEX goods_receipt_invoice_key ON goods_receipt_invoice (economic_group_id, access_key) WHERE deleted_at IS NULL;
CREATE INDEX goods_receipt_invoice_receipt_id_idx ON goods_receipt_invoice (receipt_id);
CREATE INDEX goods_receipt_invoice_branch_id_idx ON goods_receipt_invoice (branch_id);
CALL app.apply_table_standard('public.goods_receipt_invoice');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON goods_receipt_invoice
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'receipt_id', 'access_key', 'known', 'deleted_at'
  );
CREATE POLICY goods_receipt_invoice_select ON goods_receipt_invoice FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_goods_receipt_invoice WITH (security_invoker = true) AS SELECT * FROM goods_receipt_invoice WHERE deleted_at IS NULL;
GRANT SELECT ON goods_receipt_invoice, v_goods_receipt_invoice TO farmaerp_app;

-- Confere uma chave lida para a filial e devolve o que o sistema sabe da nota. O número, a série
-- e o CNPJ do emitente saem da própria chave; o nome e o valor, da nota ou do resumo, se houver.
CREATE FUNCTION app.goods_receipt_key(p_branch public.branch, p_group_id uuid, p_access_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  key text := pg_catalog.regexp_replace(pg_catalog.upper(COALESCE(p_access_key, '')), '[^0-9A-Z]', '', 'g');
  invoice public.purchase_invoice;
  summary public.purchase_invoice_summary;
  emitter text;
  supplier_name text;
BEGIN
  IF NOT app.is_valid_access_key(key) OR pg_catalog.substr(key, 21, 2) <> '55' THEN
    RAISE EXCEPTION 'A chave de acesso é inválida.'
      USING ERRCODE = 'FA646', DETAIL = 'Chave fora do padrão, com dígito errado ou de outro modelo.';
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.goods_receipt_invoice gi
     WHERE gi.economic_group_id = p_group_id AND gi.access_key = key AND gi.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Esta nota já foi recebida.'
      USING ERRCODE = 'FA568', DETAIL = 'Chave com recebimento registrado na rede.';
  END IF;
  emitter := pg_catalog.substr(key, 7, 14);
  SELECT * INTO invoice FROM public.purchase_invoice i
   WHERE i.economic_group_id = p_group_id AND i.access_key = key AND i.deleted_at IS NULL;
  SELECT * INTO summary FROM public.purchase_invoice_summary s
   WHERE s.economic_group_id = p_group_id AND s.access_key = key AND s.deleted_at IS NULL
   ORDER BY (s.branch_id = p_branch.id) DESC
   LIMIT 1;
  IF COALESCE(invoice.branch_id, summary.branch_id) <> p_branch.id THEN
    RAISE EXCEPTION 'Esta nota é de outra filial.'
      USING ERRCODE = 'FA569', DETAIL = pg_catalog.format('Nota da filial %s lida na filial %s.',
                                                          COALESCE(invoice.branch_id, summary.branch_id), p_branch.id);
  END IF;
  IF invoice.cancelled_at IS NOT NULL OR invoice.status = 'cancelled' OR summary.situation IN (2, 3) THEN
    RAISE EXCEPTION 'Esta nota foi cancelada pelo fornecedor.'
      USING ERRCODE = 'FA570', DETAIL = 'Recebimento de nota cancelada ou denegada.';
  END IF;
  SELECT COALESCE(NULLIF(s.trade_name, ''), s.legal_name) INTO supplier_name FROM public.supplier s
   WHERE s.economic_group_id = p_group_id AND s.cnpj = emitter AND s.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'accessKey', key,
    'known', invoice.id IS NOT NULL OR summary.id IS NOT NULL,
    'supplierName', COALESCE(supplier_name, invoice.emitter_name, summary.emitter_name),
    'emitterCnpj', emitter,
    'number', pg_catalog.substr(key, 26, 9)::integer,
    'series', pg_catalog.substr(key, 23, 3)::integer,
    'total', COALESCE(invoice.invoice_total, summary.total),
    'issuedAt', COALESCE(invoice.issued_at, summary.issued_at)
  );
END;
$$;

-- Chave lida no app: confere e devolve os dados para a lista da tela.
CREATE FUNCTION app.check_goods_receipt_key(p_branch_id uuid, p_access_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('purchases.receive', p_branch_id);
BEGIN
  RETURN app.goods_receipt_key(target, app.current_user_group(), p_access_key);
END;
$$;

-- Registra o recebimento: as notas lidas e os volumes da entrega. O mesmo id pedido de novo
-- devolve o registro já feito (o app pode repetir o envio depois de uma queda de conexão).
CREATE FUNCTION app.register_goods_receipt(p_id uuid, p_branch_id uuid, p_access_keys text[], p_volumes integer) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('purchases.receive', p_branch_id);
  group_id uuid := app.current_user_group();
  receipt public.goods_receipt;
  info jsonb;
  key text;
  seen text[] := '{}';
  searching integer := 0;
  has_certificate boolean;
BEGIN
  IF p_id IS NOT NULL THEN
    SELECT * INTO receipt FROM public.goods_receipt g
     WHERE g.id = p_id AND g.received_by = app.current_user_id() AND g.deleted_at IS NULL;
    IF FOUND THEN
      RETURN pg_catalog.jsonb_build_object(
        'id', receipt.id, 'branchName', target.name, 'receivedAt', receipt.received_at, 'volumes', receipt.volumes,
        'invoices', (SELECT pg_catalog.count(*) FROM public.goods_receipt_invoice gi WHERE gi.receipt_id = receipt.id AND gi.deleted_at IS NULL),
        'searching', 0);
    END IF;
  END IF;
  IF p_volumes IS NULL OR p_volumes NOT BETWEEN 1 AND 9999 THEN
    RAISE EXCEPTION 'A quantidade de volumes é inválida.'
      USING ERRCODE = 'FA571', DETAIL = 'Volumes fora de 1 a 9999.';
  END IF;
  IF COALESCE(pg_catalog.cardinality(p_access_keys), 0) NOT BETWEEN 1 AND 100 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Recebimento sem nota ou com mais de 100 notas.';
  END IF;
  INSERT INTO public.goods_receipt (id, economic_group_id, branch_id, received_by, volumes)
  VALUES (COALESCE(p_id, uuidv7()), group_id, target.id, app.current_user_id(), p_volumes)
  RETURNING * INTO receipt;
  has_certificate := EXISTS (
    SELECT 1 FROM public.branch_certificate bc
     WHERE bc.branch_id = target.id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
  );
  FOREACH key IN ARRAY p_access_keys LOOP
    -- A mesma nota lida duas vezes na entrega conta uma vez.
    key := pg_catalog.regexp_replace(pg_catalog.upper(COALESCE(key, '')), '[^0-9A-Z]', '', 'g');
    CONTINUE WHEN key = ANY (seen);
    info := app.goods_receipt_key(target, group_id, key);
    seen := seen || key;
    INSERT INTO public.goods_receipt_invoice (economic_group_id, branch_id, receipt_id, access_key, known)
    VALUES (group_id, target.id, receipt.id, key, (info ->> 'known')::boolean);
    -- Sem o XML no sistema: a busca pela chave começa sozinha (ciência e download pela rotina).
    IF has_certificate
       AND NOT EXISTS (SELECT 1 FROM public.purchase_invoice i
                        WHERE i.economic_group_id = group_id AND i.access_key = key AND i.deleted_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM public.purchase_key_request r
                        WHERE r.branch_id = target.id AND r.access_key = key AND r.status = 'pending' AND r.deleted_at IS NULL) THEN
      INSERT INTO public.branch_dfe_sync (economic_group_id, branch_id, enabled)
      VALUES (group_id, target.id, false)
      ON CONFLICT (branch_id) WHERE deleted_at IS NULL DO NOTHING;
      INSERT INTO public.purchase_key_request (economic_group_id, branch_id, access_key, requested_by)
      VALUES (group_id, target.id, key, app.current_user_id());
      searching := searching + 1;
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object(
    'id', receipt.id, 'branchName', target.name, 'receivedAt', receipt.received_at, 'volumes', receipt.volumes,
    'invoices', pg_catalog.cardinality(seen), 'searching', searching);
END;
$$;

-- Recebimentos com as notas de cada um. p_mine: só os da própria pessoa (tela do app).
CREATE FUNCTION app.goods_receipt_rows(p_branch_ids uuid[], p_mine boolean, p_limit integer) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(row ORDER BY received_at DESC, id DESC), '[]'::jsonb)
    FROM (
      SELECT g.id, g.received_at,
             pg_catalog.jsonb_build_object(
               'id', g.id, 'branchId', g.branch_id, 'branchName', b.name, 'receivedAt', g.received_at,
               'receivedByName', u.name, 'volumes', g.volumes,
               'invoices', (
                 SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'accessKey', gi.access_key,
                          'number', pg_catalog.substr(gi.access_key, 26, 9)::integer,
                          'series', pg_catalog.substr(gi.access_key, 23, 3)::integer,
                          'emitterCnpj', pg_catalog.substr(gi.access_key, 7, 14),
                          'supplierName', COALESCE(NULLIF(sp.trade_name, ''), sp.legal_name, i.emitter_name, sm.emitter_name),
                          'invoiceId', i.id,
                          'total', COALESCE(i.invoice_total, sm.total)) ORDER BY gi.created_at, gi.id), '[]'::jsonb)
                   FROM public.goods_receipt_invoice gi
                   LEFT JOIN public.purchase_invoice i
                     ON i.economic_group_id = gi.economic_group_id AND i.access_key = gi.access_key AND i.deleted_at IS NULL
                   LEFT JOIN public.purchase_invoice_summary sm
                     ON sm.branch_id = gi.branch_id AND sm.access_key = gi.access_key AND sm.deleted_at IS NULL
                   LEFT JOIN public.supplier sp
                     ON sp.economic_group_id = gi.economic_group_id AND sp.cnpj = pg_catalog.substr(gi.access_key, 7, 14) AND sp.deleted_at IS NULL
                  WHERE gi.receipt_id = g.id AND gi.deleted_at IS NULL)
             ) AS row
        FROM public.goods_receipt g
        JOIN public.branch b ON b.id = g.branch_id
        JOIN public.user_account u ON u.id = g.received_by
       WHERE g.economic_group_id = (SELECT app.current_user_group()) AND g.deleted_at IS NULL
         AND g.branch_id = ANY (p_branch_ids)
         AND (NOT p_mine OR g.received_by = (SELECT app.current_user_id()))
       ORDER BY g.received_at DESC, g.id DESC
       LIMIT p_limit
    ) t
$$;

-- Tela do app: as filiais em que a pessoa pode receber e os últimos recebimentos dela.
CREATE FUNCTION app.goods_receipt_home() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name, b.id)
        FROM public.branch b
       WHERE b.id = ANY ((SELECT app.permitted_branch_ids('purchases.receive'))::uuid[]) AND b.deleted_at IS NULL
    ), '[]'::jsonb),
    'recent', app.goods_receipt_rows((SELECT app.permitted_branch_ids('purchases.receive'))::uuid[], true, 10))
$$;

-- Retaguarda: os recebimentos dos últimos dias nas filiais que a pessoa vê nas compras.
CREATE FUNCTION app.goods_receipts(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.goods_receipt_rows(
    ARRAY(
      SELECT id FROM pg_catalog.unnest(
        (SELECT app.permitted_branch_ids('purchases.view'))::uuid[] || (SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]
        || (SELECT app.permitted_branch_ids('purchases.receive'))::uuid[]) AS id
       WHERE p_branch_id IS NULL OR id = p_branch_id),
    false, 100)
$$;

-- Painel da entrada: cada nota ganha o recebimento na loja (quem, quando, volumes e filial).
CREATE OR REPLACE FUNCTION app.purchase_entry_panel(p_branch_id uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  WITH visible AS (
    SELECT i.*,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it WHERE it.invoice_id = i.id AND it.deleted_at IS NULL) AS item_count,
           (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it
             WHERE it.invoice_id = i.id AND it.deleted_at IS NULL AND it.product_id IS NULL) AS pending_count,
           (SELECT k.status FROM public.purchase_checkin k WHERE k.invoice_id = i.id AND k.deleted_at IS NULL) AS checkin_status,
           (SELECT pg_catalog.jsonb_build_object('received_at', g.received_at, 'received_by_name', ru.name, 'volumes', g.volumes,
                                                 'branch_id', g.branch_id, 'branch_name', gb.name)
              FROM public.goods_receipt_invoice gi
              JOIN public.goods_receipt g ON g.id = gi.receipt_id
              JOIN public.branch gb ON gb.id = g.branch_id
              JOIN public.user_account ru ON ru.id = g.received_by
             WHERE gi.economic_group_id = i.economic_group_id AND gi.access_key = i.access_key AND gi.deleted_at IS NULL) AS receipt
      FROM public.purchase_invoice i
     WHERE i.economic_group_id = (SELECT app.current_user_group()) AND i.deleted_at IS NULL
       AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
       AND (i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
       AND (i.status IN ('review', 'not_postable') OR i.created_at > pg_catalog.now() - interval '90 days')
  ), flagged AS (
    SELECT v.*,
           v.status = 'review' AS for_entry,
           pg_catalog.array_remove(ARRAY[
             CASE WHEN v.status = 'review' AND v.pending_count > 0 THEN 'unlinked' END,
             CASE WHEN v.status = 'review' AND v.confirmation IN ('pending', 'unavailable') THEN 'unconfirmed' END,
             CASE WHEN v.status = 'review' AND v.confirmation = 'mismatch' THEN 'mismatch' END,
             CASE WHEN v.cancelled_at IS NOT NULL AND v.status IN ('review', 'posted') THEN 'issuer_cancelled' END,
             CASE WHEN v.status = 'not_postable' THEN 'not_postable' END,
             CASE WHEN v.status = 'review' AND v.checkin_status = 'divergent' THEN 'checkin_divergent' END,
             CASE WHEN v.checkin_status = 'accepted' THEN 'entry_error' END
           ], NULL) AS problems
      FROM visible v
  ), waiting AS (
    SELECT pg_catalog.count(*) AS n FROM public.purchase_invoice_summary s
     WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
       AND s.operation_type = 1 AND s.situation = 1
       AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
       AND (s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR s.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
  )
  SELECT pg_catalog.jsonb_build_object(
    'cards', pg_catalog.jsonb_build_object(
      'for_entry', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry),
      'confirmed', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation = 'confirmed'),
      'authorization', (SELECT pg_catalog.count(*) FROM flagged f WHERE f.for_entry AND f.confirmation <> 'confirmed')
                       + (SELECT w.n FROM waiting w),
      'awaiting_summaries', (SELECT w.n FROM waiting w)),
    'problems', (
      SELECT pg_catalog.jsonb_object_agg(code, total) FROM (
        SELECT c.code, (SELECT pg_catalog.count(*) FROM flagged f WHERE c.code = ANY (f.problems)) AS total
          FROM pg_catalog.unnest(ARRAY['unlinked', 'unconfirmed', 'mismatch', 'issuer_cancelled', 'not_postable',
                                       'checkin_divergent', 'entry_error']) AS c(code)
      ) t),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', f.id, 'branch_id', f.branch_id, 'branch_name', b.name, 'supplier_id', f.supplier_id,
               'supplier_name', COALESCE(s.trade_name, s.legal_name, f.emitter_name), 'emitter_cnpj', f.emitter_cnpj,
               'emitter_name', f.emitter_name, 'access_key', f.access_key, 'series', f.series, 'number', f.number,
               'issued_at', f.issued_at, 'authorized_at', f.authorized_at, 'protocol_number', f.protocol_number,
               'operation_type', f.operation_type, 'purpose', f.purpose, 'environment', f.environment,
               'products_total', f.products_total, 'discount_total', f.discount_total, 'freight_total', f.freight_total,
               'insurance_total', f.insurance_total, 'other_total', f.other_total, 'ipi_total', f.ipi_total,
               'st_total', f.st_total, 'invoice_total', f.invoice_total, 'status', f.status,
               'not_postable_reason', f.not_postable_reason, 'source', f.source, 'confirmation', f.confirmation,
               'confirmation_required', f.confirmation_required, 'cancelled_at', f.cancelled_at, 'created_at', f.created_at,
               'item_count', f.item_count, 'pending_count', f.pending_count, 'for_entry', f.for_entry, 'checkin_status', f.checkin_status,
               'receipt', f.receipt,
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.check_goods_receipt_key(uuid, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.register_goods_receipt(uuid, uuid, text[], integer) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.goods_receipt_home() TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.goods_receipts(uuid) TO farmaerp_app;
