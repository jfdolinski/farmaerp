-- Up Migration

-- Código de barras do lote.
--   * Todo lote ganha um EAN-13 gerado pelo sistema, começando com "29" (faixa de uso interno), único
--     na rede. O lote novo já nasce com ele; os que existem recebem agora, na ordem de criação.
--   * O código não muda depois de criado (nem quando o número ou a validade do lote são corrigidos).
--   * A retaguarda mostra o código nos lotes do produto e nos lotes da nota; a pesquisa de estoque
--     aceita o código.
--   * O caixa recebe o código junto com os lotes da filial: lido no caixa, entra o produto com aquele
--     lote. O formato da carga do caixa muda, então os caixas recarregam tudo uma vez.

-- Geração ------------------------------------------------------------------------------------------

-- 10 dígitos depois do "29" e antes do dígito verificador.
CREATE SEQUENCE product_batch_barcode_seq MINVALUE 1 MAXVALUE 9999999999 NO CYCLE;

-- EAN-13 a partir dos 12 primeiros dígitos: pesos 1 e 3 alternados, da esquerda para a direita.
CREATE FUNCTION app.ean13(p_body text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_body || ((10 - pg_catalog.sum(
           pg_catalog.substr(p_body, i, 1)::integer * CASE WHEN i % 2 = 0 THEN 3 ELSE 1 END) % 10) % 10)::text
    FROM pg_catalog.generate_series(1, 12) AS i
   WHERE p_body ~ '^[0-9]{12}$'
$$;

CREATE FUNCTION app.next_batch_barcode() RETURNS text
LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.ean13('29' || pg_catalog.lpad(pg_catalog.nextval('public.product_batch_barcode_seq')::text, 10, '0'))
$$;

ALTER TABLE product_batch ADD COLUMN barcode text;

-- Os lotes que já existem, na ordem em que foram criados. Sem marcar mudança para o caixa a cada um:
-- o formato novo da carga já faz os caixas recarregarem tudo.
ALTER TABLE product_batch DISABLE TRIGGER track_sync_change;
DO $$
DECLARE
  row_id uuid;
BEGIN
  FOR row_id IN SELECT pb.id FROM public.product_batch pb WHERE pb.barcode IS NULL ORDER BY pb.created_at, pb.id LOOP
    UPDATE public.product_batch SET barcode = app.next_batch_barcode() WHERE id = row_id;
  END LOOP;
END;
$$;
ALTER TABLE product_batch ENABLE TRIGGER track_sync_change;

ALTER TABLE product_batch
  ALTER COLUMN barcode SET NOT NULL,
  ADD CONSTRAINT product_batch_barcode_check CHECK (barcode ~ '^29[0-9]{11}$' AND app.is_valid_gtin(barcode));
CREATE UNIQUE INDEX product_batch_barcode_key ON product_batch (barcode);

-- Lote novo: o código é sempre o do sistema.
CREATE FUNCTION app.fill_batch_barcode() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  NEW.barcode := app.next_batch_barcode();
  RETURN NEW;
END;
$$;
CREATE TRIGGER fill_barcode BEFORE INSERT ON product_batch
  FOR EACH ROW EXECUTE FUNCTION app.fill_batch_barcode();

-- O código não muda.
DROP TRIGGER block_immutable_columns ON product_batch;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_batch
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'product_id', 'ms_original', 'barcode');

CREATE OR REPLACE VIEW v_product_batch WITH (security_invoker = true) AS
  SELECT * FROM product_batch WHERE deleted_at IS NULL;

-- Retaguarda: estoque por lote com o código -------------------------------------------------------

DROP FUNCTION app.stock_overview(text, uuid, uuid, boolean, integer);
CREATE FUNCTION app.stock_overview(
  p_query text DEFAULT NULL, p_branch_id uuid DEFAULT NULL, p_product_id uuid DEFAULT NULL,
  p_include_zero boolean DEFAULT false, p_limit integer DEFAULT 200
) RETURNS TABLE (
  balance_id uuid, branch_id uuid, branch_name text, product_id uuid, product_code bigint, product_name text,
  batch_id uuid, batch_number text, expires_on date, ms_registration text, ms_original text,
  base_ms text, quantity numeric, is_expired boolean, days_to_expire integer,
  ms_diverges boolean, needs_batch boolean, batch_barcode text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw,
           app.local_today() AS today
  )
  SELECT sb.id, sb.branch_id, b.name, sb.product_id, p.code, p.display_name,
         sb.batch_id, pb.batch_number, pb.expires_on, pb.ms_registration, pb.ms_original,
         cp.ms_registration, sb.quantity,
         COALESCE(pb.expires_on < input.today, false),
         (pb.expires_on - input.today)::integer,
         pb.ms_registration IS DISTINCT FROM cp.ms_registration AND pb.id IS NOT NULL AND cp.ms_registration IS NOT NULL,
         sb.batch_id IS NULL AND sb.quantity <> 0 AND app.batch_required(sb.product_id, sb.branch_id),
         pb.barcode
    FROM public.stock_balance sb
   CROSS JOIN input
    JOIN public.branch b ON b.id = sb.branch_id
    JOIN public.product p ON p.id = sb.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.product_batch pb ON pb.id = sb.batch_id
   WHERE sb.deleted_at IS NULL
     AND (COALESCE(p_include_zero, false) OR sb.quantity <> 0)
     AND (p_branch_id IS NULL OR sb.branch_id = p_branch_id)
     AND (p_product_id IS NULL OR sb.product_id = p_product_id)
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR pg_catalog.upper(COALESCE(pb.batch_number, '')) = pg_catalog.upper(input.raw)
       OR pb.barcode = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = input.raw AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, b.name, pb.expires_on NULLS FIRST, sb.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500)
$$;

-- Retaguarda: lotes da nota com o código do lote no estoque (depois que a nota cria o lote) --------

CREATE OR REPLACE FUNCTION app.purchase_invoice_items(p_invoice_id uuid)
RETURNS TABLE (
  id uuid, item_number smallint, supplier_code text, barcode text, description text, ncm text, cfop text, unit text,
  quantity numeric, unit_price numeric, products_value numeric, discount_value numeric, st_value numeric, ipi_value numeric,
  anvisa_code text, pmc numeric, product_id uuid, product_code bigint, product_name text, match_source text,
  fraction numeric, stock_quantity numeric, catalog_ms text, ms_differs boolean, sale_price numeric, pmc_below_price boolean,
  batches jsonb
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT it.id, it.item_number, it.supplier_code, it.barcode, it.description, it.ncm, it.cfop, it.unit, it.quantity,
         it.unit_price, it.products_value, it.discount_value, it.st_value, it.ipi_value, it.anvisa_code, it.pmc,
         it.product_id, p.code, p.display_name, it.match_source, computed.fraction,
         pg_catalog.round(it.quantity * computed.fraction, 3), cp.ms_registration,
         COALESCE(it.anvisa_code ~ '^[0-9]{13}$' AND cp.ms_registration IS NOT NULL AND cp.ms_registration <> it.anvisa_code, false),
         computed.price, COALESCE(it.pmc < computed.price, false),
         COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'number', b.batch_number, 'quantity', b.quantity, 'manufacturedOn', b.manufactured_on::text,
                    'expiresOn', b.expires_on::text,
                    'barcode', (SELECT pb.barcode FROM public.v_product_batch pb
                                 WHERE pb.branch_id = it.branch_id AND pb.product_id = it.product_id
                                   AND pg_catalog.upper(pb.batch_number) = pg_catalog.upper(b.batch_number)))
                    ORDER BY b.expires_on, b.batch_number)
                     FROM public.v_purchase_invoice_item_batch b WHERE b.item_id = it.id), '[]'::jsonb)
    FROM public.v_purchase_invoice_item it
    LEFT JOIN public.v_product p ON p.id = it.product_id
    LEFT JOIN public.v_catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN LATERAL (
      SELECT CASE WHEN it.product_id IS NULL THEN NULL
                  ELSE COALESCE(it.posted_fraction, app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id)) END AS fraction,
             CASE WHEN it.product_id IS NULL THEN NULL ELSE app.effective_price(it.product_id, it.branch_id) END AS price
    ) AS computed ON true
   WHERE it.invoice_id = p_invoice_id
   ORDER BY it.item_number
$$;

-- Caixa: os lotes descem com o código ----------------------------------------------------------------

CREATE OR REPLACE FUNCTION app.pdv_stock_data(p_branch_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN app.pdv_product_in_scope(ids.id, p_branch_id) THEN pg_catalog.jsonb_build_object(
           'quantity', app.branch_stock_quantity(ids.id, p_branch_id),
           'batches', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', pb.id, 'number', pb.batch_number, 'expires_on', pb.expires_on,
                      'quantity', sb.quantity, 'barcode', pb.barcode) ORDER BY pb.expires_on, pb.batch_number)
               FROM public.stock_balance sb
               JOIN public.product_batch pb ON pb.id = sb.batch_id AND pb.deleted_at IS NULL
              WHERE sb.product_id = ids.id AND sb.branch_id = p_branch_id AND sb.deleted_at IS NULL
                AND sb.quantity <> 0
           ), '[]'::jsonb)
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
$$;

-- Formato novo: os caixas recarregam tudo uma vez e recebem o código dos lotes.
CREATE OR REPLACE FUNCTION app.pdv_sync_format() RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT 11 $$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.stock_overview(text, uuid, uuid, boolean, integer) TO farmaerp_app;
