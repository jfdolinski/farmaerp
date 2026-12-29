-- Up Migration

-- Fornecedor pessoa física (pedido de 28/12/2026): dono de imóvel alugado, prestador autônomo. O
-- documento do cadastro passa a ser CPF ou CNPJ, com o dígito conferido nos dois casos, para lançar
-- despesas, títulos e a importação de contas a pagar no nome da pessoa. A coluna continua se chamando
-- cnpj: guarda 14 posições (CNPJ) ou 11 números (CPF). A nota de compra segue só com CNPJ
-- (purchase_invoice.emitter_cnpj), então a entrada de mercadoria e a devolução não mudam.

ALTER TABLE supplier DROP CONSTRAINT supplier_cnpj_check;
ALTER TABLE supplier ADD CONSTRAINT supplier_cnpj_check CHECK (app.is_valid_cnpj(cnpj) OR app.is_valid_cpf(cnpj));
COMMENT ON COLUMN supplier.cnpj IS 'CNPJ (14 posições) ou CPF (11 números) do fornecedor.';

-- Importação de contas a pagar: igual à 0300, aceitando também o CPF na coluna do documento.
CREATE OR REPLACE FUNCTION app.import_payables(p_branch_id uuid, p_rows jsonb, p_apply boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branch public.branch;
  v_today date := app.local_today();
  v_suppliers_new integer;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'O arquivo de contas a pagar não está no formato esperado.'
      USING ERRCODE = 'FA389', DETAIL = 'Arquivo vazio ou com mais de 5.000 linhas.';
  END IF;
  SELECT b.* INTO v_branch FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = v_group;
  IF v_branch.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  PERFORM app.require_branch_permission('payables.import', v_branch.id);

  -- Prévia e importação podem rodar na mesma transação.
  DROP TABLE IF EXISTS pg_temp.payable_import_row, pg_temp.payable_import_result;
  CREATE TEMP TABLE payable_import_row ON COMMIT DROP AS
  SELECT x.*,
         CASE WHEN x.cnpj_ok AND x.number IS NOT NULL AND x.due_date IS NOT NULL
              THEN x.cnpj || '|' || x.due_date::text || '|' || x.number END AS import_key
    FROM (
      SELECT (r ->> 'line')::integer AS line,
             pg_catalog.regexp_replace(COALESCE(r ->> 'cnpj', ''), '[^0-9]', '', 'g') AS cnpj,
             -- O CPF só vale sem letras no texto: os números de um CNPJ com letras não viram CPF.
             (app.is_valid_cnpj(pg_catalog.regexp_replace(COALESCE(r ->> 'cnpj', ''), '[^0-9]', '', 'g'))
               OR app.is_valid_cpf(COALESCE(app.clean_document(r ->> 'cnpj'), ''))) AS cnpj_ok,
             NULLIF(pg_catalog.left(pg_catalog.upper(pg_catalog.btrim(COALESCE(r ->> 'name', ''))), 150), '') AS name,
             CASE WHEN pg_catalog.length(pg_catalog.btrim(COALESCE(r ->> 'number', ''))) BETWEEN 1 AND 60
                  THEN pg_catalog.upper(pg_catalog.btrim(r ->> 'number')) END AS number,
             CASE WHEN (r ->> 'due_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN (r ->> 'due_date')::date END AS due_date,
             app.payable_import_amount(r ->> 'amount') AS amount,
             CASE WHEN COALESCE(r ->> 'discount', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'discount') END AS discount,
             CASE WHEN COALESCE(r ->> 'surcharge', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'surcharge') END AS surcharge,
             CASE WHEN COALESCE(r ->> 'bank_fee', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'bank_fee') END AS bank_fee
        FROM pg_catalog.jsonb_array_elements(p_rows) r) x;

  -- Situação de cada linha; o primeiro motivo que aparecer é o que a prévia mostra.
  CREATE TEMP TABLE payable_import_result ON COMMIT DROP AS
  SELECT r.*, s.id AS supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name, r.name) AS supplier_name,
         CASE
           WHEN NOT r.cnpj_ok THEN 'cnpj'
           WHEN r.number IS NULL THEN 'number'
           WHEN r.due_date IS NULL OR r.due_date < DATE '2000-01-01' OR r.due_date > v_today + 7300 THEN 'due_date'
           WHEN r.amount IS NULL OR r.amount <= 0 THEN 'amount'
           WHEN r.discount IS NULL OR r.surcharge IS NULL OR r.bank_fee IS NULL
                OR r.amount - r.discount + r.surcharge + r.bank_fee <= 0 THEN 'adjustments'
           WHEN s.id IS NULL AND r.name IS NULL THEN 'name'
           WHEN r.line <> (SELECT pg_catalog.min(o.line) FROM payable_import_row o WHERE o.import_key = r.import_key) THEN 'duplicate'
         END AS reason,
         EXISTS (SELECT 1 FROM public.purchase_payable p
                  WHERE p.economic_group_id = v_group AND p.import_key = r.import_key) AS existing
    FROM payable_import_row r
    LEFT JOIN public.supplier s ON s.economic_group_id = v_group AND s.cnpj = r.cnpj AND s.deleted_at IS NULL AND r.cnpj_ok;

  SELECT pg_catalog.count(DISTINCT cnpj) INTO v_suppliers_new FROM payable_import_result
   WHERE reason IS NULL AND NOT existing AND supplier_id IS NULL;

  IF p_apply THEN
    -- Fornecedor novo: o CPF ou CNPJ e o nome da primeira linha dele no arquivo.
    INSERT INTO public.supplier (economic_group_id, cnpj, legal_name)
    SELECT DISTINCT ON (r.cnpj) v_group, r.cnpj, r.name FROM payable_import_result r
     WHERE r.reason IS NULL AND NOT r.existing AND r.supplier_id IS NULL
     ORDER BY r.cnpj, r.line;
    INSERT INTO public.purchase_payable (
      economic_group_id, branch_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee, is_import, import_key)
    SELECT v_group, v_branch.id, s.id, 1, r.number, r.due_date, r.amount, r.discount, r.surcharge, r.bank_fee, true, r.import_key
      FROM payable_import_result r
      JOIN public.supplier s ON s.economic_group_id = v_group AND s.cnpj = r.cnpj AND s.deleted_at IS NULL
     WHERE r.reason IS NULL AND NOT r.existing
     ORDER BY r.line;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'applied', p_apply, 'branch_id', v_branch.id, 'branch_name', v_branch.name,
    'lines', (SELECT pg_catalog.count(*) FROM payable_import_result),
    'new', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NULL AND NOT existing),
    'existing', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NULL AND existing),
    'refused', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NOT NULL),
    'amount_new', (SELECT COALESCE(pg_catalog.sum(amount - discount + surcharge + bank_fee), 0) FROM payable_import_result WHERE reason IS NULL AND NOT existing),
    'suppliers_new', v_suppliers_new,
    'rows', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'line', r.line, 'status', CASE WHEN r.reason IS NOT NULL THEN 'refused' WHEN r.existing THEN 'existing' ELSE 'new' END,
               'reason', r.reason, 'cnpj', r.cnpj, 'supplier_name', r.supplier_name,
               'supplier_new', r.cnpj_ok AND r.supplier_id IS NULL, 'number', r.number, 'due_date', r.due_date,
               'amount', r.amount, 'amount_due', r.amount - r.discount + r.surcharge + r.bank_fee) ORDER BY r.line), '[]'::jsonb)
              FROM payable_import_result r));
END;
$$;

-- Pedido de compra por extenso: igual à 0290, com CPF ou CNPJ conforme o fornecedor.
CREATE OR REPLACE FUNCTION app.purchase_order_text(p_order_id uuid) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_lines text;
  v_count integer;
BEGIN
  SELECT o.number, o.created_at, b.name AS branch_name, b.cnpj AS branch_cnpj, co.legal_name AS company_name,
         s.legal_name AS supplier_name, s.cnpj AS supplier_cnpj
    INTO v_row
    FROM public.purchase_order o
    JOIN public.branch b ON b.id = o.branch_id
    JOIN public.company co ON co.id = b.company_id
    JOIN public.supplier s ON s.id = o.supplier_id
   WHERE o.id = p_order_id;
  SELECT pg_catalog.count(*), pg_catalog.string_agg(
           pg_catalog.format('%s. %s - %s%s%s', x.line, x.name, app.purchase_order_quantity_text(x.quantity, x.pack),
             CASE WHEN x.supplier_code IS NOT NULL THEN ' - cód. do fornecedor ' || x.supplier_code ELSE '' END,
             CASE WHEN x.barcode IS NOT NULL THEN ' - cód. de barras ' || x.barcode ELSE '' END),
           E'\n' ORDER BY x.line)
    INTO v_count, v_lines
    FROM (SELECT pg_catalog.row_number() OVER (ORDER BY p.display_name, oi.product_id) AS line, p.display_name AS name,
                 oi.quantity, oi.pack, oi.supplier_code,
                 (SELECT bc.code FROM public.product_barcode bc
                   WHERE bc.product_id = oi.product_id AND bc.deleted_at IS NULL
                   ORDER BY bc.is_primary DESC, bc.is_internal, bc.created_at, bc.id LIMIT 1) AS barcode
            FROM public.purchase_order_item oi JOIN public.product p ON p.id = oi.product_id
           WHERE oi.order_id = p_order_id AND oi.deleted_at IS NULL) x;
  RETURN pg_catalog.format(
    E'Pedido nº %s, de %s\nDe: %s - %s (CNPJ %s)\nPara: %s (%s %s)\n\nProdutos (%s):\n%s\n\nPor favor, confirmem o recebimento do pedido e o prazo de entrega.\n\nAtenciosamente,\n%s',
    v_row.number, app.br_date((v_row.created_at AT TIME ZONE 'America/Sao_Paulo')::date), v_row.company_name, v_row.branch_name, v_row.branch_cnpj,
    v_row.supplier_name, CASE WHEN pg_catalog.length(v_row.supplier_cnpj) = 11 THEN 'CPF' ELSE 'CNPJ' END, v_row.supplier_cnpj, v_count, COALESCE(v_lines, '-'), v_row.branch_name);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.import_payables(uuid, jsonb, boolean) TO farmaerp_app;
