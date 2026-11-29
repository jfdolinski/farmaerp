-- Up Migration

-- Informações do produto no caixa: o custo médio da filial passa a descer com o produto. Quando o
-- custo muda (entrada, estorno ou manutenção da nota), o produto desce de novo para a filial.

CREATE OR REPLACE FUNCTION app.pdv_product_data(p_branch_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN app.pdv_product_in_scope(ids.id, p_branch_id) THEN pg_catalog.jsonb_build_object(
           'code', p.code,
           'name', p.display_name,
           'unit', p.unit,
           'manufacturer', COALESCE(m.name, p.own_manufacturer),
           'active_ingredient', cp.active_ingredient,
           'controlled_class', cp.controlled_class,
           'ms_registration', cp.ms_registration,
           -- Sem o Catálogo, vale o NCM/CEST próprio (vindo da importação das notas).
           'ncm', COALESCE(cp.ncm, p.own_ncm),
           'cest', COALESCE(cp.cest, p.own_cest),
           'status', s.status,
           'price', app.effective_price(p.id, p_branch_id),
           'fraction_quantity', p.fraction_quantity,
           'batch_required', app.batch_required(p.id, p_branch_id),
           -- Hierarquia do motor de regras, para o PDV aplicar os descontos automáticos.
           'discount_subject', app.product_discount_subject(p.id),
           -- Desconto máximo em vigor (motor de regras) e até quando vale; vazio é sem regra.
           'max_discount', (SELECT r.value FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'max_discount_until', (SELECT r.valid_to FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'cashback', (SELECT r.value FROM app.resolve_product_rule('cashback', p.id, p_branch_id) r LIMIT 1),
           -- Custo médio da filial (o último do histórico); vazio quando o produto nunca entrou por nota.
           -- O caixa só mostra para quem vê compras.
           'average_cost', (SELECT pc.average_cost FROM public.product_cost pc
                             WHERE pc.product_id = p.id AND pc.branch_id = p_branch_id AND pc.deleted_at IS NULL
                             ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1),
           'barcodes', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', pb.id, 'code', pb.code, 'is_primary', pb.is_primary,
                      'fraction_quantity', pb.fraction_quantity) ORDER BY pb.code)
               FROM public.product_barcode pb
              WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.scan_enabled
           ), '[]'::jsonb),
           -- Tributação do Catálogo; sem ela, a própria do cliente (importação), no mesmo formato.
           'taxes', COALESCE((
             SELECT pg_catalog.jsonb_agg(
                      pg_catalog.to_jsonb(t) - ARRAY[
                        'catalog_product_id', 'tax_regime', 'state', 'created_at', 'updated_at', 'deleted_at',
                        'version', 'updated_by', 'trace_id'
                      ] ORDER BY t.valid_from)
               FROM public.catalog_product_tax t
              WHERE t.catalog_product_id = p.catalog_product_id AND t.tax_regime = c.tax_regime
                AND t.state = b.state AND t.deleted_at IS NULL
                AND t.valid_from >= COALESCE((
                  SELECT pg_catalog.max(cur.valid_from) FROM public.catalog_product_tax cur
                   WHERE cur.catalog_product_id = p.catalog_product_id AND cur.tax_regime = c.tax_regime
                     AND cur.state = b.state AND cur.deleted_at IS NULL AND cur.valid_from <= app.local_today()
                ), '-infinity'::date)
           ), (
             SELECT pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
                      'id', r.id,
                      'valid_from', (r.source_emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
                      'cfop', r.cfop, 'origin', r.origin, 'benefit_code', r.benefit_code,
                      'icms_cst', r.icms_cst, 'icms_csosn', r.icms_csosn, 'icms_rate', r.icms_rate,
                      'pis_cst', r.pis_cst, 'pis_rate', r.pis_rate, 'cofins_cst', r.cofins_cst, 'cofins_rate', r.cofins_rate,
                      'own', true))
               FROM public.product_tax_rule r
              WHERE r.product_id = p.id AND r.tax_regime = c.tax_regime AND r.state = b.state AND r.deleted_at IS NULL
                -- O caixa precisa de PIS e COFINS para montar a nota.
                AND r.pis_cst IS NOT NULL AND r.cofins_cst IS NOT NULL
           ), '[]'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.product p ON p.id = ids.id
    LEFT JOIN public.branch b ON b.id = p_branch_id
    LEFT JOIN public.company c ON c.id = b.company_id
    LEFT JOIN public.product_branch_status s ON s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
$$;

CREATE FUNCTION app.track_product_cost() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('product', NEW.product_id, NEW.economic_group_id, NEW.branch_id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON product_cost
  FOR EACH ROW EXECUTE FUNCTION app.track_product_cost();
REVOKE ALL ON FUNCTION app.track_product_cost() FROM PUBLIC;
