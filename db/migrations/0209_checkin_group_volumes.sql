-- Up Migration

-- Conferência da entrada: pela quantidade da nota, em grupo, e os volumes da nota no recebimento.
--   1. Conferir pela quantidade da nota: quem tem a permissão grava a conferência com as
--      quantidades da nota, sem contar (a tela continua servindo para corrigir o fracionamento
--      antes). A conferência e a auditoria dizem que foi sem contagem.
--   2. Volumes da nota: o frete do XML (transp/vol/qVol) entra na leitura da chave no Suri Equipe,
--      para o recebedor comparar com o que chegou, e na lista de recebimentos da retaguarda.
--      Nota sem XML no sistema ou sem volumes no frete não tem o número: o app avisa.
--   3. Conferência em grupo (retaguarda): várias notas do mesmo fornecedor e da mesma filial numa
--      contagem só, com o mesmo produto somado numa linha. O banco reparte o contado entre as notas
--      na ordem do número; a falta ou a sobra fica na última nota do produto, que segue o fluxo de
--      sempre (recontagem ou aceite). Notas de fornecedores diferentes ou com produto sem ligação
--      não entram no grupo.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.checkin_by_invoice', 'Compras', 'Fazer a conferência (check-in) pela quantidade da nota, sem contagem');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL AND p.code = 'purchases.checkin_by_invoice'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também confere pela quantidade da nota (a função é a mesma de antes).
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
     'products.view', 'products.abc_manage', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive', 'purchases.checkin_by_invoice',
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

-- Como foi a última contagem: pela quantidade da nota (sem contar) e o grupo em que ela foi feita.
ALTER TABLE purchase_checkin
  ADD COLUMN by_invoice boolean NOT NULL DEFAULT false,
  ADD COLUMN group_ref uuid;
CREATE OR REPLACE VIEW v_purchase_checkin WITH (security_invoker = true) AS SELECT * FROM purchase_checkin WHERE deleted_at IS NULL;

-- Volumes do frete da nota (soma de transp/vol/qVol). Sem o dado, ou com zero, devolve nulo.
CREATE FUNCTION app.purchase_invoice_volumes(p_content jsonb) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT NULLIF(LEAST(COALESCE(pg_catalog.sum((v ->> 'qVol')::numeric), 0), 999999), 0)::integer
    FROM pg_catalog.jsonb_array_elements(
      CASE pg_catalog.jsonb_typeof(p_content #> '{transp,vol}')
        WHEN 'array' THEN p_content #> '{transp,vol}'
        WHEN 'object' THEN pg_catalog.jsonb_build_array(p_content #> '{transp,vol}')
        ELSE '[]'::jsonb END) AS v
   WHERE v ->> 'qVol' ~ '^[0-9]{1,9}$'
$$;

-- Volumes das notas de um recebimento: a soma das que informam e quantas não têm o número
-- (sem XML no sistema ou sem volumes no frete).
CREATE FUNCTION app.goods_receipt_invoice_volumes(p_receipt_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'expected', pg_catalog.sum(x.volumes),
           'unknown', pg_catalog.count(*) FILTER (WHERE x.volumes IS NULL))
    FROM (
      SELECT app.purchase_invoice_volumes(i.content) AS volumes
        FROM public.goods_receipt_invoice gi
        LEFT JOIN public.purchase_invoice i
          ON i.economic_group_id = gi.economic_group_id AND i.access_key = gi.access_key AND i.deleted_at IS NULL
       WHERE gi.receipt_id = p_receipt_id AND gi.deleted_at IS NULL
    ) x
$$;

-- Chave lida no app: agora com os volumes da nota.
CREATE OR REPLACE FUNCTION app.goods_receipt_key(p_branch branch, p_group_id uuid, p_access_key text)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    -- Volumes do frete da nota (transp/vol/qVol): só com o XML no sistema e quando o fornecedor informou.
    'hasXml', invoice.id IS NOT NULL,
    'volumes', app.purchase_invoice_volumes(invoice.content),
    'issuedAt', COALESCE(invoice.issued_at, summary.issued_at)
  );
END;
$function$;

-- Recebimentos: cada nota com os volumes dela e o recebimento com a soma das notas.
CREATE OR REPLACE FUNCTION app.goods_receipt_rows(p_branch_ids uuid[], p_mine boolean, p_limit integer)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT COALESCE(pg_catalog.jsonb_agg(row ORDER BY received_at DESC, id DESC), '[]'::jsonb)
    FROM (
      SELECT g.id, g.received_at,
             pg_catalog.jsonb_build_object(
               'id', g.id, 'branchId', g.branch_id, 'branchName', b.name, 'receivedAt', g.received_at,
               'receivedByName', u.name, 'volumes', g.volumes,
               'invoiceVolumes', app.goods_receipt_invoice_volumes(g.id),
               'invoices', (
                 SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'accessKey', gi.access_key,
                          'number', pg_catalog.substr(gi.access_key, 26, 9)::integer,
                          'series', pg_catalog.substr(gi.access_key, 23, 3)::integer,
                          'emitterCnpj', pg_catalog.substr(gi.access_key, 7, 14),
                          'supplierName', COALESCE(NULLIF(sp.trade_name, ''), sp.legal_name, i.emitter_name, sm.emitter_name),
                          'invoiceId', i.id, 'volumes', app.purchase_invoice_volumes(i.content),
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
$function$;

-- Painel da entrada: os volumes da nota e a soma das notas do recebimento.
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
                                                 'invoice_volumes', app.goods_receipt_invoice_volumes(g.id),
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
               'receipt', f.receipt, 'volumes', app.purchase_invoice_volumes(f.content),
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$function$;

-- Grava uma contagem da nota (já travada e com a permissão conferida por quem chama).
CREATE FUNCTION app.record_purchase_checkin(
  p_invoice public.purchase_invoice, p_counts jsonb, p_by_invoice boolean, p_group_ref uuid
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := p_invoice;
  v_checkin public.purchase_checkin;
  v_blocker text;
  v_divergent uuid[];
  v_attempt smallint;
  v_status text;
  v_items integer;
BEGIN
  v_blocker := app.purchase_checkin_blocker(v_invoice);
  IF v_blocker IS NOT NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = v_blocker;
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL FOR UPDATE;
  IF v_checkin.status IN ('done', 'accepted') THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = v_checkin.status;
  END IF;
  IF p_counts IS NULL OR pg_catalog.jsonb_typeof(p_counts) <> 'array' THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Lista da contagem.';
  END IF;
  SELECT pg_catalog.count(*) INTO v_items FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL;
  IF pg_catalog.jsonb_array_length(p_counts) <> v_items
     OR (SELECT pg_catalog.count(DISTINCT e ->> 'item_id') FROM pg_catalog.jsonb_array_elements(p_counts) e) <> v_items
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_counts) e
        WHERE NOT EXISTS (SELECT 1 FROM public.purchase_invoice_item it
                           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND it.id::text = e ->> 'item_id')
           OR pg_catalog.jsonb_typeof(e -> 'stock_quantity') IS DISTINCT FROM 'number'
           OR (e ->> 'stock_quantity')::numeric < 0 OR (e ->> 'stock_quantity')::numeric > 99999999
           OR (e ->> 'stock_quantity')::numeric <> pg_catalog.round((e ->> 'stock_quantity')::numeric, 3))
  THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Itens ou quantidades da contagem.';
  END IF;

  IF v_checkin.id IS NULL THEN
    INSERT INTO public.purchase_checkin (economic_group_id, branch_id, invoice_id, status, attempts, counted_by, by_invoice, group_ref)
    VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'divergent', 1, app.current_user_id(), p_by_invoice, p_group_ref)
    RETURNING * INTO v_checkin;
  ELSE
    UPDATE public.purchase_checkin k
       SET attempts = k.attempts + 1, counted_by = app.current_user_id(), counted_at = pg_catalog.now(),
           by_invoice = p_by_invoice, group_ref = p_group_ref
     WHERE k.id = v_checkin.id RETURNING * INTO v_checkin;
  END IF;
  v_attempt := v_checkin.attempts;
  -- Fracionamento de agora (vínculo do fornecedor, código de barras ou produto); a quantidade na
  -- unidade da nota fica junto, para a falta e para os lotes.
  INSERT INTO public.purchase_checkin_count (
    economic_group_id, branch_id, checkin_id, item_id, attempt, invoice_quantity, counted_quantity, fraction, invoice_stock, counted_stock
  )
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_checkin.id, x.id, v_attempt, x.quantity,
         pg_catalog.round(x.counted / x.fraction, 4), x.fraction, pg_catalog.round(x.quantity * x.fraction, 3), x.counted
    FROM (
      SELECT it.id, it.quantity, (e ->> 'stock_quantity')::numeric AS counted,
             app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS fraction
        FROM pg_catalog.jsonb_array_elements(p_counts) e
        JOIN public.purchase_invoice_item it ON it.id::text = e ->> 'item_id'
    ) x;
  SELECT pg_catalog.array_agg(c.item_id ORDER BY c.item_id) INTO v_divergent FROM public.purchase_checkin_count c
   WHERE c.checkin_id = v_checkin.id AND c.attempt = v_attempt AND c.counted_stock <> c.invoice_stock;
  v_status := CASE WHEN v_divergent IS NULL THEN 'done' ELSE 'divergent' END;
  UPDATE public.purchase_checkin k SET status = v_status WHERE k.id = v_checkin.id;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'checkin_counted',
          -- Sem contagem ou em grupo: a auditoria diz (só quando foi assim).
          pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
            'attempt', v_attempt, 'status', v_status, 'divergent_items', COALESCE(pg_catalog.cardinality(v_divergent), 0),
            'by_invoice', NULLIF(p_by_invoice, false), 'grouped', NULLIF(p_group_ref IS NOT NULL, false))),
          app.current_user_id());
  RETURN pg_catalog.jsonb_build_object('status', v_status, 'attempt', v_attempt, 'divergent', COALESCE(pg_catalog.to_jsonb(v_divergent), '[]'::jsonb));
END;
$$;

-- A contagem de uma nota (a tela da nota): o mesmo de antes, pela gravação comum.
CREATE OR REPLACE FUNCTION app.submit_purchase_checkin(p_invoice_id uuid, p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
BEGIN
  PERFORM app.require_purchase_permission('purchases.checkin', v_invoice.branch_id);
  RETURN app.record_purchase_checkin(v_invoice, p_counts, false, NULL);
END;
$$;

-- As notas de um grupo, conferidas: de 2 a 30, da mesma filial e do mesmo fornecedor, todas prontas
-- para a conferência (produtos ligados, Sefaz confirmada) e sem conferência terminada.
-- p_permission: a permissão pedida em cada nota; nulo aceita qualquer uma das duas da conferência.
CREATE FUNCTION app.purchase_checkin_group_invoices(p_invoice_ids uuid[], p_lock boolean, p_permission text) RETURNS SETOF public.purchase_invoice
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(p_invoice_ids) AS x WHERE x IS NOT NULL ORDER BY x);
  current_id uuid;
  v public.purchase_invoice;
  first public.purchase_invoice;
  v_blocker text;
  v_status text;
BEGIN
  IF COALESCE(pg_catalog.cardinality(ids), 0) NOT BETWEEN 2 AND 30 THEN
    RAISE EXCEPTION 'A conferência em grupo precisa de 2 a 30 notas da mesma filial.'
      USING ERRCODE = 'FA589', DETAIL = pg_catalog.format('%s notas no grupo.', COALESCE(pg_catalog.cardinality(ids), 0));
  END IF;
  FOREACH current_id IN ARRAY ids LOOP
    IF p_lock THEN
      v := app.lock_purchase_invoice(current_id);
    ELSE
      SELECT * INTO v FROM public.purchase_invoice i
       WHERE i.id = current_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
      IF NOT FOUND THEN
        RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
          USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', current_id);
      END IF;
    END IF;
    IF p_permission IS NOT NULL OR NOT app.has_permission('purchases.checkin_by_invoice', v.branch_id) THEN
      PERFORM app.require_purchase_permission(COALESCE(p_permission, 'purchases.checkin'), v.branch_id);
    END IF;
    IF first.id IS NULL THEN
      first := v;
    ELSIF v.branch_id <> first.branch_id THEN
      RAISE EXCEPTION 'A conferência em grupo precisa de 2 a 30 notas da mesma filial.'
        USING ERRCODE = 'FA589', DETAIL = 'Notas de filiais diferentes.';
    ELSIF v.supplier_id <> first.supplier_id THEN
      RAISE EXCEPTION 'As notas escolhidas são de fornecedores diferentes.'
        USING ERRCODE = 'FA588', DETAIL = pg_catalog.format('Notas %s e %s.', first.id, v.id);
    END IF;
    v_blocker := app.purchase_checkin_blocker(v);
    IF v_blocker = 'unlinked' THEN
      RAISE EXCEPTION 'Há nota com produto sem ligação no grupo.'
        USING ERRCODE = 'FA590', DETAIL = pg_catalog.format('Nota %s.', v.id);
    ELSIF v_blocker IS NOT NULL THEN
      RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.'
        USING ERRCODE = 'FA628', DETAIL = pg_catalog.format('%s (nota %s)', v_blocker, v.id);
    END IF;
    SELECT k.status INTO v_status FROM public.purchase_checkin k WHERE k.invoice_id = v.id AND k.deleted_at IS NULL;
    IF v_status IN ('done', 'accepted') THEN
      RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.'
        USING ERRCODE = 'FA630', DETAIL = pg_catalog.format('%s (nota %s)', v_status, v.id);
    END IF;
    RETURN NEXT v;
  END LOOP;
END;
$$;

-- Os itens das notas do grupo, na ordem em que o contado é repartido (número da nota, item), com
-- o esperado em unidades de estoque e o esperado dos itens anteriores do mesmo produto.
CREATE FUNCTION app.purchase_checkin_group_items(p_invoice_ids uuid[])
RETURNS TABLE (item_id uuid, invoice_id uuid, product_id uuid, expected numeric, expected_before numeric, is_last boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT x.id, x.invoice_id, x.product_id, x.expected,
         COALESCE(pg_catalog.sum(x.expected) OVER (w ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0),
         pg_catalog.row_number() OVER w = pg_catalog.count(*) OVER (PARTITION BY x.product_id)
    FROM (
      SELECT it.id, it.invoice_id, it.product_id, it.item_number, i.number, i.series,
             pg_catalog.round(it.quantity * app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id), 3) AS expected
        FROM public.purchase_invoice_item it
        JOIN public.purchase_invoice i ON i.id = it.invoice_id
       WHERE it.invoice_id = ANY (p_invoice_ids) AND it.deleted_at IS NULL
    ) x
  WINDOW w AS (PARTITION BY x.product_id ORDER BY x.number, x.series, x.invoice_id, x.item_number, x.id)
$$;

-- Tela da conferência em grupo: as notas e os produtos (o mesmo produto numa linha só). Cega como
-- a da nota: a quantidade das notas não vai para a tela.
CREATE FUNCTION app.purchase_checkin_group(p_invoice_ids uuid[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  invoices public.purchase_invoice[] := ARRAY(SELECT g FROM app.purchase_checkin_group_invoices(p_invoice_ids, false, NULL) AS g);
  ids uuid[] := ARRAY(SELECT (g).id FROM pg_catalog.unnest(invoices) AS g);
  first public.purchase_invoice := invoices[1];
BEGIN
  RETURN pg_catalog.jsonb_build_object(
    'branch_id', first.branch_id,
    'branch_name', (SELECT b.name FROM public.branch b WHERE b.id = first.branch_id),
    'supplier_name', (SELECT COALESCE(NULLIF(s.trade_name, ''), s.legal_name) FROM public.supplier s WHERE s.id = first.supplier_id),
    'can_count', app.has_permission('purchases.checkin', first.branch_id),
    'can_fill', app.has_permission('purchases.checkin_by_invoice', first.branch_id),
    'can_edit_fraction', app.has_permission('purchases.manage', first.branch_id),
    'invoices', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', i.id, 'number', i.number, 'series', i.series, 'issued_at', i.issued_at, 'invoice_total', i.invoice_total,
               'item_count', (SELECT pg_catalog.count(*) FROM public.purchase_invoice_item it WHERE it.invoice_id = i.id AND it.deleted_at IS NULL),
               'checkin_status', k.status, 'attempts', k.attempts)
             ORDER BY i.number, i.series, i.id)
        FROM pg_catalog.unnest(invoices) AS i
        LEFT JOIN public.purchase_checkin k ON k.invoice_id = i.id AND k.deleted_at IS NULL),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(row ORDER BY name, product_id)
        FROM (
          SELECT p.id AS product_id, p.display_name AS name,
                 pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
                   'product_id', p.id, 'product_name', p.display_name,
                   'descriptions', pg_catalog.to_jsonb(ARRAY(SELECT DISTINCT d FROM pg_catalog.unnest(pg_catalog.array_agg(it.description)) AS d ORDER BY d)),
                   'supplier_codes', pg_catalog.to_jsonb(ARRAY(SELECT DISTINCT d FROM pg_catalog.unnest(pg_catalog.array_agg(it.supplier_code)) AS d ORDER BY d)),
                   'units', pg_catalog.to_jsonb(ARRAY(SELECT DISTINCT d FROM pg_catalog.unnest(pg_catalog.array_agg(it.unit)) AS d ORDER BY d)),
                   'invoice_numbers', pg_catalog.to_jsonb(ARRAY(SELECT DISTINCT d FROM pg_catalog.unnest(pg_catalog.array_agg(i.number)) AS d ORDER BY d)),
                   'barcodes', pg_catalog.to_jsonb(ARRAY(
                     SELECT DISTINCT d FROM pg_catalog.unnest(
                       pg_catalog.array_remove(pg_catalog.array_agg(it.barcode), NULL)
                       || ARRAY(SELECT pb.code FROM public.product_barcode pb WHERE pb.product_id = p.id AND pb.deleted_at IS NULL)) AS d
                      ORDER BY d)),
                   -- O fracionamento aparece quando é um só nos itens do produto; muda pelo vínculo do fornecedor.
                   'fraction', CASE WHEN pg_catalog.min(f.fraction) = pg_catalog.max(f.fraction) THEN pg_catalog.min(f.fraction) END,
                   'fraction_item_id', (pg_catalog.array_agg(it.id ORDER BY i.number, it.item_number)
                                          FILTER (WHERE it.product_supplier_id IS NOT NULL))[1],
                   'batch_required', app.batch_required(p.id, first.branch_id),
                   'divergent', pg_catalog.bool_or(c.counted_stock IS DISTINCT FROM c.invoice_stock) FILTER (WHERE c.id IS NOT NULL))) AS row
            FROM public.purchase_invoice_item it
            JOIN public.purchase_invoice i ON i.id = it.invoice_id
            JOIN public.product p ON p.id = it.product_id
            CROSS JOIN LATERAL (SELECT app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS fraction) f
            LEFT JOIN public.purchase_checkin k ON k.invoice_id = i.id AND k.deleted_at IS NULL
            LEFT JOIN public.purchase_checkin_count c
                   ON c.checkin_id = k.id AND c.item_id = it.id AND c.attempt = k.attempts AND c.deleted_at IS NULL
           WHERE it.invoice_id = ANY (ids) AND it.deleted_at IS NULL
           GROUP BY p.id, p.display_name
        ) t
    ), '[]'::jsonb));
END;
$$;

-- Compara o contado de um produto com a soma das notas do grupo, sem revelar a quantidade.
CREATE FUNCTION app.purchase_checkin_group_compare(p_invoice_ids uuid[], p_product_id uuid, p_stock_quantity numeric) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT (g).id FROM app.purchase_checkin_group_invoices(p_invoice_ids, false, NULL) AS g);
  expected numeric;
BEGIN
  SELECT pg_catalog.sum(x.expected) INTO expected FROM app.purchase_checkin_group_items(ids) x WHERE x.product_id = p_product_id;
  IF expected IS NULL OR p_stock_quantity IS NULL OR p_stock_quantity < 0 OR p_stock_quantity > 99999999
     OR p_stock_quantity <> pg_catalog.round(p_stock_quantity, 3) THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Quantidade da comparação do grupo.';
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', CASE WHEN p_stock_quantity < expected THEN 'under'
                                                      WHEN p_stock_quantity > expected THEN 'over' ELSE 'match' END);
END;
$$;

-- Resultado de um grupo: cada nota com a situação da conferência.
CREATE FUNCTION app.purchase_checkin_group_result(p_invoice_ids uuid[], p_group_ref uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'group', p_group_ref,
    'invoices', pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                  'id', i.id, 'number', i.number, 'series', i.series, 'status', k.status,
                  'divergent', (SELECT pg_catalog.count(*) FROM public.purchase_checkin_count c
                                 WHERE c.checkin_id = k.id AND c.attempt = k.attempts AND c.deleted_at IS NULL
                                   AND c.counted_stock <> c.invoice_stock))
                ORDER BY i.number, i.series, i.id))
    FROM public.purchase_invoice i
    JOIN public.purchase_checkin k ON k.invoice_id = i.id AND k.deleted_at IS NULL
   WHERE i.id = ANY (p_invoice_ids)
$$;

-- Contagem do grupo: p_counts traz cada produto uma vez, em unidades de estoque. O contado é
-- repartido entre os itens na ordem do número da nota: cada um recebe o que a nota diz e o último
-- fica com o resto (a falta ou a sobra).
CREATE FUNCTION app.submit_purchase_checkin_group(p_invoice_ids uuid[], p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  invoices public.purchase_invoice[] := ARRAY(SELECT g FROM app.purchase_checkin_group_invoices(p_invoice_ids, true, 'purchases.checkin') AS g);
  ids uuid[] := ARRAY(SELECT (g).id FROM pg_catalog.unnest(invoices) AS g);
  ref uuid := uuidv7();
  v public.purchase_invoice;
  v_products integer;
BEGIN
  IF p_counts IS NULL OR pg_catalog.jsonb_typeof(p_counts) <> 'array' THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Lista da contagem do grupo.';
  END IF;
  SELECT pg_catalog.count(DISTINCT x.product_id) INTO v_products FROM app.purchase_checkin_group_items(ids) x;
  IF pg_catalog.jsonb_array_length(p_counts) <> v_products
     OR (SELECT pg_catalog.count(DISTINCT e ->> 'product_id') FROM pg_catalog.jsonb_array_elements(p_counts) e) <> v_products
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_counts) e
        WHERE NOT EXISTS (SELECT 1 FROM app.purchase_checkin_group_items(ids) x WHERE x.product_id::text = e ->> 'product_id')
           OR pg_catalog.jsonb_typeof(e -> 'stock_quantity') IS DISTINCT FROM 'number'
           OR (e ->> 'stock_quantity')::numeric < 0 OR (e ->> 'stock_quantity')::numeric > 99999999
           OR (e ->> 'stock_quantity')::numeric <> pg_catalog.round((e ->> 'stock_quantity')::numeric, 3))
  THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Produtos ou quantidades da contagem do grupo.';
  END IF;
  FOREACH v IN ARRAY invoices LOOP
    PERFORM app.record_purchase_checkin(v, (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_id', x.item_id,
               'stock_quantity', CASE WHEN x.is_last THEN GREATEST(c.counted - x.expected_before, 0)
                                      ELSE LEAST(GREATEST(c.counted - x.expected_before, 0), x.expected) END))
        FROM app.purchase_checkin_group_items(ids) x
        JOIN (SELECT e ->> 'product_id' AS product_id, (e ->> 'stock_quantity')::numeric AS counted
                FROM pg_catalog.jsonb_array_elements(p_counts) e) c ON c.product_id = x.product_id::text
       WHERE x.invoice_id = v.id), false, ref);
  END LOOP;
  RETURN app.purchase_checkin_group_result(ids, ref);
END;
$$;

-- Conferência pela quantidade da nota, sem contar: uma nota ou um grupo. Tem a permissão dela
-- (não pede a da contagem) e usa o fracionamento de agora.
CREATE FUNCTION app.submit_purchase_checkin_by_invoice(p_invoice_ids uuid[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(p_invoice_ids) AS x WHERE x IS NOT NULL ORDER BY x);
  invoices public.purchase_invoice[];
  ref uuid;
  v public.purchase_invoice;
BEGIN
  IF COALESCE(pg_catalog.cardinality(ids), 0) = 1 THEN
    v := app.lock_purchase_invoice(ids[1]);
    PERFORM app.require_purchase_permission('purchases.checkin_by_invoice', v.branch_id);
    invoices := ARRAY[v];
  ELSE
    invoices := ARRAY(SELECT g FROM app.purchase_checkin_group_invoices(ids, true, 'purchases.checkin_by_invoice') AS g);
    ref := uuidv7();
  END IF;
  FOREACH v IN ARRAY invoices LOOP
    PERFORM app.record_purchase_checkin(v, COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_id', it.id,
               'stock_quantity', pg_catalog.round(it.quantity * app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id), 3)))
        FROM public.purchase_invoice_item it WHERE it.invoice_id = v.id AND it.deleted_at IS NULL), '[]'::jsonb), true, ref);
  END LOOP;
  RETURN app.purchase_checkin_group_result(ids, ref);
END;
$$;

-- Tela da conferência da nota: diz se foi pela quantidade da nota, se foi em grupo e se a pessoa
-- pode conferir pela quantidade da nota.
CREATE OR REPLACE FUNCTION app.purchase_checkin(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_invoice public.purchase_invoice;
  v_checkin public.purchase_checkin;
  v_open boolean;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL;
  v_open := v_checkin.status IN ('done', 'accepted');
  RETURN pg_catalog.jsonb_build_object(
    'status', v_checkin.status, 'attempts', v_checkin.attempts, 'blocker', app.purchase_checkin_blocker(v_invoice),
    'counted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.counted_by), 'counted_at', v_checkin.counted_at,
    'accepted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.accepted_by), 'accepted_at', v_checkin.accepted_at,
    'accept_reason', v_checkin.accept_reason,
    'can_count', app.has_permission('purchases.checkin', v_invoice.branch_id),
    'by_invoice', v_checkin.by_invoice, 'grouped', v_checkin.group_ref IS NOT NULL,
    'can_fill', app.has_permission('purchases.checkin_by_invoice', v_invoice.branch_id),
    'can_accept', app.has_permission('purchases.checkin_accept', v_invoice.branch_id),
    -- O fracionamento muda pelo vínculo do fornecedor, com a conferência por terminar.
    'can_edit_fraction', v_invoice.status = 'review' AND v_checkin.status IS DISTINCT FROM 'done'
                         AND v_checkin.status IS DISTINCT FROM 'accepted' AND app.has_permission('purchases.manage', v_invoice.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
               'item_id', it.id, 'item_number', it.item_number, 'description', it.description, 'supplier_code', it.supplier_code,
               'barcode', it.barcode, 'unit', it.unit, 'product_name', p.display_name,
               'fraction', app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id),
               'fraction_editable', it.product_supplier_id IS NOT NULL,
               'barcodes', (SELECT pg_catalog.jsonb_agg(pb.code ORDER BY pb.is_primary DESC, pb.code) FROM public.product_barcode pb
                             WHERE pb.product_id = it.product_id AND pb.deleted_at IS NULL),
               'batch_required', CASE WHEN it.product_id IS NOT NULL THEN app.batch_required(it.product_id, it.branch_id) END,
               'batches', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                    'number', b.batch_number, 'quantity', CASE WHEN v_open THEN b.quantity END, 'expires_on', b.expires_on,
                                    'manufactured_on', b.manufactured_on) ORDER BY b.expires_on, b.batch_number)
                             FROM public.purchase_invoice_item_batch b WHERE b.item_id = it.id AND b.deleted_at IS NULL),
               'divergent', CASE WHEN v_checkin.id IS NOT NULL THEN
                              CASE WHEN c.counted_stock IS NOT NULL THEN c.counted_stock IS DISTINCT FROM c.invoice_stock
                                   ELSE c.counted_quantity IS DISTINCT FROM it.quantity END END,
               'invoice_quantity', CASE WHEN v_open THEN it.quantity END,
               'counted_quantity', CASE WHEN v_open THEN c.counted_quantity END,
               'invoice_stock', CASE WHEN v_open THEN c.invoice_stock END,
               'counted_stock', CASE WHEN v_open THEN c.counted_stock END))
             ORDER BY it.item_number)
        FROM public.purchase_invoice_item it
        LEFT JOIN public.product p ON p.id = it.product_id
        LEFT JOIN public.purchase_checkin_count c
               ON c.checkin_id = v_checkin.id AND c.item_id = it.id AND c.attempt = v_checkin.attempts AND c.deleted_at IS NULL
       WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
    ), '[]'::jsonb),
    'shortages', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'quantity', s.quantity, 'value', s.value, 'status', s.status)
             ORDER BY it.item_number)
        FROM public.purchase_shortage s JOIN public.purchase_invoice_item it ON it.id = s.item_id
       WHERE s.invoice_id = v_invoice.id AND s.deleted_at IS NULL
    ), '[]'::jsonb));
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_checkin_group(uuid[]) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_checkin_group_compare(uuid[], uuid, numeric) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.submit_purchase_checkin_group(uuid[], jsonb) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.submit_purchase_checkin_by_invoice(uuid[]) TO farmaerp_app;
