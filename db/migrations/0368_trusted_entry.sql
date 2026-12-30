-- Up Migration
-- Entrada confiável (pedido de 30/12/2026): a nota em conferência recebe um sinal quando o fornecedor manda
-- as notas de forma organizada. Só sinaliza: conferência, contas a pagar e lançamento continuam iguais.
--   1. Fornecedor: as últimas 10 notas lançadas sem troca de fracionamento (na conferência ou na
--      Manutenção de notas) e sem divergência aceita na conferência (entrada com erro).
--   2. Cada produto da nota: já entrou, pelo mesmo código do fornecedor, em pelo menos 10 notas, e as
--      últimas 10 sem troca de fracionamento.
--   3. O fracionamento de hoje é o mesmo dessas 10 entradas (pega a troca feita no cadastro).
--   4. A unidade da nota é a mesma dessas 10 entradas.
-- Contam as notas de todas as filiais (o fracionamento do fornecedor é da rede). Só valem as lançadas:
-- estornada, cancelada e excluída ficam fora, e a importação do histórico mora em outra tabela.
-- Nada é gravado: tudo é calculado na hora, a partir da auditoria que já existe.

-- Entradas seguidas sem problema do fornecedor, da mais recente para trás (até 10), e o que interrompeu.
-- reason: changed (fracionamento trocado), divergence (entrada com erro), few (ainda não tem 10).
CREATE FUNCTION app.purchase_supplier_streak(p_supplier_id uuid) RETURNS TABLE (clean integer, reason text)
LANGUAGE sql STABLE SECURITY DEFINER ROWS 1
SET search_path = ''
AS $$
  WITH recent AS MATERIALIZED (
    SELECT i.id, pg_catalog.row_number() OVER (ORDER BY e.created_at DESC, e.id DESC) AS n
      FROM public.purchase_invoice i
      CROSS JOIN LATERAL (
        SELECT v.created_at, v.id FROM public.purchase_invoice_event v
         WHERE v.invoice_id = i.id AND v.kind = 'posted' AND v.deleted_at IS NULL
         ORDER BY v.created_at DESC, v.id DESC LIMIT 1
      ) e
     WHERE i.supplier_id = p_supplier_id AND i.status = 'posted' AND i.deleted_at IS NULL
     ORDER BY n LIMIT 10
  ), judged AS (
    SELECT r.n,
           CASE WHEN EXISTS (SELECT 1 FROM public.purchase_invoice_audit a
                              WHERE a.invoice_id = r.id AND a.kind = 'fraction_changed' AND a.deleted_at IS NULL) THEN 'changed'
                WHEN EXISTS (SELECT 1 FROM public.purchase_checkin k
                              WHERE k.invoice_id = r.id AND k.status = 'accepted' AND k.deleted_at IS NULL) THEN 'divergence'
           END AS bad
      FROM recent r
  )
  SELECT COALESCE(pg_catalog.min(j.n) FILTER (WHERE j.bad IS NOT NULL) - 1, pg_catalog.count(*))::integer,
         COALESCE((pg_catalog.array_agg(j.bad ORDER BY j.n) FILTER (WHERE j.bad IS NOT NULL))[1],
                  CASE WHEN pg_catalog.count(*) < 10 THEN 'few' END)
    FROM judged j
$$;

-- O mesmo para um produto do fornecedor, pelo código dele (é o código que guarda o fracionamento),
-- comparando com o fracionamento e a unidade de hoje.
-- reason: changed, fraction (fracionamento de hoje diferente), unit (unidade diferente), few.
CREATE FUNCTION app.purchase_item_streak(
  p_supplier_id uuid, p_supplier_code text, p_product_id uuid, p_fraction numeric, p_unit text
) RETURNS TABLE (clean integer, reason text)
LANGUAGE sql STABLE SECURITY DEFINER ROWS 1
SET search_path = ''
AS $$
  WITH notes AS MATERIALIZED (
    -- O mesmo código em duas linhas da nota é uma entrada só.
    SELECT DISTINCT i.id
      FROM public.purchase_invoice_item it
      JOIN public.purchase_invoice i ON i.id = it.invoice_id
     WHERE it.product_id = p_product_id AND it.supplier_code = p_supplier_code AND it.deleted_at IS NULL
       AND i.supplier_id = p_supplier_id AND i.status = 'posted' AND i.deleted_at IS NULL
  ), recent AS MATERIALIZED (
    SELECT s.id, pg_catalog.row_number() OVER (ORDER BY e.created_at DESC, e.id DESC) AS n
      FROM notes s
      CROSS JOIN LATERAL (
        SELECT v.created_at, v.id FROM public.purchase_invoice_event v
         WHERE v.invoice_id = s.id AND v.kind = 'posted' AND v.deleted_at IS NULL
         ORDER BY v.created_at DESC, v.id DESC LIMIT 1
      ) e
     ORDER BY n LIMIT 10
  ), judged AS (
    SELECT r.n, x.bad
      FROM recent r
      CROSS JOIN LATERAL (
        SELECT CASE
                 WHEN pg_catalog.bool_or(EXISTS (
                   SELECT 1 FROM public.purchase_invoice_audit a
                    WHERE a.invoice_id = r.id AND a.kind = 'fraction_changed' AND a.deleted_at IS NULL
                      AND a.detail ->> 'item_number' = it.item_number::text)) THEN 'changed'
                 WHEN pg_catalog.bool_or(it.posted_fraction IS DISTINCT FROM p_fraction) THEN 'fraction'
                 WHEN pg_catalog.bool_or(pg_catalog.upper(pg_catalog.btrim(it.unit)) <> pg_catalog.upper(pg_catalog.btrim(p_unit))) THEN 'unit'
               END AS bad
          FROM public.purchase_invoice_item it
         WHERE it.invoice_id = r.id AND it.product_id = p_product_id AND it.supplier_code = p_supplier_code AND it.deleted_at IS NULL
      ) x
  )
  SELECT COALESCE(pg_catalog.min(j.n) FILTER (WHERE j.bad IS NOT NULL) - 1, pg_catalog.count(*))::integer,
         COALESCE((pg_catalog.array_agg(j.bad ORDER BY j.n) FILTER (WHERE j.bad IS NOT NULL))[1],
                  CASE WHEN pg_catalog.count(*) < 10 THEN 'few' END)
    FROM judged j
$$;

-- O que tira o sinal da própria nota, qualquer que seja o histórico: cancelada pelo emitente, XML diferente
-- do autorizado ou conferência que não bateu.
CREATE FUNCTION app.purchase_trust_blocker(p_invoice_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN i.cancelled_at IS NOT NULL THEN 'cancelled'
              WHEN i.confirmation = 'mismatch' THEN 'mismatch'
              WHEN EXISTS (SELECT 1 FROM public.purchase_checkin k
                            WHERE k.invoice_id = i.id AND k.status IN ('divergent', 'accepted') AND k.deleted_at IS NULL) THEN 'divergence'
         END
    FROM public.purchase_invoice i WHERE i.id = p_invoice_id
$$;

-- Das notas informadas, as confiáveis. Para o painel: cada fornecedor e cada produto é olhado uma vez só,
-- e os produtos só quando o fornecedor já passou.
CREATE FUNCTION app.trusted_purchase_invoices(p_invoice_ids uuid[]) RETURNS TABLE (invoice_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH notes AS MATERIALIZED (
    SELECT i.id, i.supplier_id FROM public.purchase_invoice i
     WHERE i.id = ANY (p_invoice_ids) AND i.status = 'review' AND i.deleted_at IS NULL
       AND app.purchase_trust_blocker(i.id) IS NULL
       AND EXISTS (SELECT 1 FROM public.purchase_invoice_item it WHERE it.invoice_id = i.id AND it.deleted_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM public.purchase_invoice_item it
                        WHERE it.invoice_id = i.id AND it.deleted_at IS NULL AND it.product_id IS NULL)
  ), suppliers AS MATERIALIZED (
    SELECT s.supplier_id
      FROM (SELECT DISTINCT n.supplier_id FROM notes n) s
      CROSS JOIN LATERAL app.purchase_supplier_streak(s.supplier_id) k
     WHERE k.clean >= 10
  ), lines AS MATERIALIZED (
    SELECT n.id, n.supplier_id, it.supplier_code, it.product_id, pg_catalog.upper(pg_catalog.btrim(it.unit)) AS unit,
           app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS fraction
      FROM notes n
      JOIN suppliers s ON s.supplier_id = n.supplier_id
      JOIN public.purchase_invoice_item it ON it.invoice_id = n.id AND it.deleted_at IS NULL
  ), weak AS MATERIALIZED (
    SELECT d.supplier_id, d.supplier_code, d.product_id, d.unit, d.fraction
      FROM (SELECT DISTINCT l.supplier_id, l.supplier_code, l.product_id, l.unit, l.fraction FROM lines l) d
      CROSS JOIN LATERAL app.purchase_item_streak(d.supplier_id, d.supplier_code, d.product_id, d.fraction, d.unit) k
     WHERE k.clean < 10
  )
  SELECT n.id FROM notes n
    JOIN suppliers s ON s.supplier_id = n.supplier_id
   WHERE n.id NOT IN (
     SELECT l.id FROM lines l
       JOIN weak w ON w.supplier_id = l.supplier_id AND w.supplier_code = l.supplier_code AND w.product_id = l.product_id
                  AND w.unit = l.unit AND w.fraction = l.fraction)
$$;

-- A nota aberta: o sinal ou o que falta. Vazio quando a nota não está em conferência.
CREATE FUNCTION app.purchase_invoice_trust(p_invoice_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH note AS MATERIALIZED (
    SELECT i.id, i.supplier_id, app.purchase_trust_blocker(i.id) AS blocker
      FROM public.purchase_invoice i
     WHERE i.id = p_invoice_id AND i.economic_group_id = app.current_user_group() AND i.status = 'review' AND i.deleted_at IS NULL
       AND (app.has_permission('purchases.view', i.branch_id) OR app.has_permission('purchases.manage', i.branch_id))
  ), lines AS MATERIALIZED (
    -- Uma linha por código do fornecedor e unidade: o produto em dois lotes não conta duas vezes.
    SELECT n.supplier_id, it.supplier_code, it.product_id, pg_catalog.upper(pg_catalog.btrim(it.unit)) AS unit,
           app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS fraction,
           pg_catalog.min(it.item_number) AS item_number, pg_catalog.min(it.description) AS description
      FROM note n
      JOIN public.purchase_invoice_item it ON it.invoice_id = n.id AND it.deleted_at IS NULL
     GROUP BY 1, 2, 3, 4, 5
  ), judged AS MATERIALIZED (
    SELECT l.item_number, COALESCE(p.display_name, l.description) AS name,
           CASE WHEN l.product_id IS NULL THEN 0 ELSE k.clean END AS clean,
           CASE WHEN l.product_id IS NULL THEN 'unlinked' ELSE k.reason END AS reason
      FROM lines l
      LEFT JOIN public.product p ON p.id = l.product_id
      LEFT JOIN LATERAL app.purchase_item_streak(l.supplier_id, l.supplier_code, l.product_id, l.fraction, l.unit) k
             ON l.product_id IS NOT NULL
  )
  SELECT pg_catalog.jsonb_build_object(
    'trusted', n.blocker IS NULL AND s.clean >= 10 AND EXISTS (SELECT 1 FROM judged) AND NOT EXISTS (SELECT 1 FROM judged j WHERE j.clean < 10),
    'required', 10,
    'blocker', n.blocker,
    'supplier', pg_catalog.jsonb_build_object('clean', s.clean, 'reason', s.reason),
    'products', (SELECT pg_catalog.count(*) FROM judged),
    'products_ok', (SELECT pg_catalog.count(*) FROM judged j WHERE j.clean >= 10),
    'missing', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', j.item_number, 'name', j.name, 'clean', j.clean, 'reason', j.reason) ORDER BY j.item_number)
        FROM judged j WHERE j.clean < 10
    ), '[]'::jsonb))
    FROM note n
    CROSS JOIN LATERAL app.purchase_supplier_streak(n.supplier_id) s
$$;

-- Painel da entrada (0356): cada nota ganha "trusted".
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
  ), trusted AS MATERIALIZED (
    SELECT t.invoice_id
      FROM app.trusted_purchase_invoices(ARRAY(SELECT f.id FROM flagged f WHERE f.for_entry)) t
  ), waiting AS (
    SELECT pg_catalog.count(*) AS n FROM public.purchase_invoice_summary s
     WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL AND s.invoice_id IS NULL
       AND s.operation_type = 1 AND s.situation = 1 AND NOT s.dismissed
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
               'trusted', f.id IN (SELECT t.invoice_id FROM trusted t), 'receipt', f.receipt, 'volumes', app.purchase_invoice_volumes(f.content),
               'problems', pg_catalog.to_jsonb(f.problems))
             ORDER BY f.for_entry DESC, f.created_at DESC, f.id DESC)
        FROM flagged f
        JOIN public.branch b ON b.id = f.branch_id
        LEFT JOIN public.supplier s ON s.id = f.supplier_id
    ), '[]'::jsonb)
  )
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_invoice_trust(uuid) TO farmaerp_app;
