-- Manutenção de notas: a lista de notas lançadas passa a trazer todos os dados do cabeçalho da nota
-- (chave, protocolo, autorização, finalidade, razão social do emitente, totais e origem).
-- O tipo de retorno muda, por isso a função é recriada; filtros, ordem e limite continuam os mesmos.
DROP FUNCTION app.list_posted_purchase_invoices(uuid, date, date, text, bigint, integer);

CREATE FUNCTION app.list_posted_purchase_invoices(
  p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_supplier text DEFAULT NULL,
  p_number bigint DEFAULT NULL, p_limit integer DEFAULT 500
)
RETURNS TABLE (
  id uuid, branch_id uuid, branch_name text, supplier_id uuid, supplier_name text, emitter_cnpj text, series integer,
  number bigint, issued_at timestamptz, invoice_total numeric, item_count bigint, posted_at timestamptz,
  has_return boolean,
  access_key text, protocol_number text, authorized_at timestamptz, purpose smallint, emitter_name text,
  products_total numeric, discount_total numeric, freight_total numeric, insurance_total numeric, other_total numeric,
  ipi_total numeric, st_total numeric, source text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT i.id, i.branch_id, b.name, i.supplier_id, COALESCE(s.trade_name, s.legal_name, i.emitter_name), i.emitter_cnpj,
         i.series, i.number, i.issued_at, i.invoice_total,
         (SELECT pg_catalog.count(*) FROM public.v_purchase_invoice_item it WHERE it.invoice_id = i.id),
         (SELECT pg_catalog.max(e.created_at) FROM public.v_purchase_invoice_event e WHERE e.invoice_id = i.id AND e.kind = 'posted'),
         EXISTS (SELECT 1 FROM public.v_purchase_return r WHERE r.invoice_id = i.id),
         i.access_key, i.protocol_number, i.authorized_at, i.purpose, i.emitter_name,
         i.products_total, i.discount_total, i.freight_total, i.insurance_total, i.other_total,
         i.ipi_total, i.st_total, i.source
    FROM public.v_purchase_invoice i
    JOIN public.branch b ON b.id = i.branch_id
    LEFT JOIN public.supplier s ON s.id = i.supplier_id
   WHERE i.status = 'posted'
     AND (p_branch_id IS NULL OR i.branch_id = p_branch_id)
     AND (p_from IS NULL OR i.issued_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR i.issued_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_number IS NULL OR i.number = p_number)
     AND (NULLIF(pg_catalog.btrim(p_supplier), '') IS NULL
          OR COALESCE(s.trade_name, '') || ' ' || COALESCE(s.legal_name, '') || ' ' || i.emitter_name
             ILIKE '%' || pg_catalog.btrim(p_supplier) || '%'
          OR (pg_catalog.regexp_replace(p_supplier, '\D', '', 'g') <> ''
              AND i.emitter_cnpj LIKE '%' || pg_catalog.regexp_replace(p_supplier, '\D', '', 'g') || '%'))
   ORDER BY i.issued_at DESC, i.id DESC
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 500), 1), 500)
$$;
REVOKE ALL ON FUNCTION app.list_posted_purchase_invoices(uuid, date, date, text, bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.list_posted_purchase_invoices(uuid, date, date, text, bigint, integer) TO farmaerp_app;
