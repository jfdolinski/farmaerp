-- Up Migration

-- Importação do crediário de outro sistema (contas a receber em aberto). O arquivo vem detalhado,
-- uma linha por produto de cada nota; cada nota vira uma venda do sistema anterior com uma parcela
-- de crediário no vencimento da nota. O número da nota é a chave: importar de novo não duplica.
-- A venda do sistema anterior fica numa tabela própria: não mexe no estoque, não gera comissão nem
-- NFC-e e não entra no Painel nem nos relatórios de vendas; aparece só no crediário (PDV, extrato
-- e score). Multa e juros correm desde o vencimento original, pela regra da filial, como em
-- qualquer parcela.
-- Cliente: o vínculo guardado de uma importação anterior, senão o CPF do arquivo (cadastrado ou
-- novo), senão a escolha da prévia (cliente já cadastrado ou CPF/CNPJ digitado).
-- Permissão por filial: credit.import (nenhum perfil recebe por padrão).

INSERT INTO permission (code, module, name) VALUES
  ('credit.import', 'Crediário', 'Importar o crediário de outro sistema');

-- Cliente do sistema anterior (o código dele lá) ligado ao cliente daqui.
CREATE TABLE customer_legacy_link (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  legacy_code text NOT NULL CONSTRAINT customer_legacy_link_code_check CHECK (pg_catalog.length(legacy_code) BETWEEN 1 AND 60),
  customer_id uuid NOT NULL REFERENCES customer (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX customer_legacy_link_key ON customer_legacy_link (economic_group_id, legacy_code) WHERE deleted_at IS NULL;
CREATE INDEX customer_legacy_link_customer_idx ON customer_legacy_link (customer_id);
CALL app.apply_table_standard('public.customer_legacy_link');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_legacy_link
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'legacy_code', 'customer_id');
CREATE POLICY customer_legacy_link_select ON customer_legacy_link FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_customer_legacy_link WITH (security_invoker = true) AS
  SELECT * FROM customer_legacy_link WHERE deleted_at IS NULL;

-- Venda do sistema anterior que ficou no crediário.
CREATE TABLE legacy_credit_sale (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  note_number text NOT NULL CONSTRAINT legacy_credit_sale_note_check CHECK (note_number ~ '^[0-9A-Za-z./-]{1,20}$'),
  legacy_customer_code text NOT NULL CONSTRAINT legacy_credit_sale_customer_code_check CHECK (pg_catalog.length(legacy_customer_code) BETWEEN 1 AND 60),
  issued_at timestamptz NOT NULL,
  due_date date NOT NULL,
  total numeric(12, 2) NOT NULL CONSTRAINT legacy_credit_sale_total_check CHECK (total > 0),
  imported_by uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX legacy_credit_sale_note_key ON legacy_credit_sale (branch_id, note_number) WHERE deleted_at IS NULL;
CREATE INDEX legacy_credit_sale_economic_group_id_idx ON legacy_credit_sale (economic_group_id);
CREATE INDEX legacy_credit_sale_customer_idx ON legacy_credit_sale (customer_id);
CREATE INDEX legacy_credit_sale_imported_by_idx ON legacy_credit_sale (imported_by);
CALL app.apply_table_standard('public.legacy_credit_sale');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON legacy_credit_sale
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'customer_id', 'note_number', 'legacy_customer_code', 'issued_at', 'due_date', 'total',
    'imported_by', 'deleted_at'
  );
-- Como as parcelas: só pelas funções do crediário.
CREATE POLICY legacy_credit_sale_select ON legacy_credit_sale FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_legacy_credit_sale WITH (security_invoker = true) AS
  SELECT * FROM legacy_credit_sale WHERE deleted_at IS NULL;

-- Produtos da venda do sistema anterior. Sem produto achado pelo código antigo, fica só o código.
CREATE TABLE legacy_credit_sale_item (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  legacy_sale_id uuid NOT NULL REFERENCES legacy_credit_sale (id),
  line smallint NOT NULL CONSTRAINT legacy_credit_sale_item_line_check CHECK (line BETWEEN 1 AND 999),
  product_id uuid REFERENCES product (id),
  legacy_product_code text NOT NULL CONSTRAINT legacy_credit_sale_item_code_check CHECK (pg_catalog.length(legacy_product_code) BETWEEN 1 AND 60),
  quantity numeric(14, 3) NOT NULL CONSTRAINT legacy_credit_sale_item_quantity_check CHECK (quantity > 0),
  unit_price numeric(12, 2) NOT NULL CONSTRAINT legacy_credit_sale_item_unit_price_check CHECK (unit_price >= 0),
  total numeric(12, 2) NOT NULL CONSTRAINT legacy_credit_sale_item_total_check CHECK (total >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX legacy_credit_sale_item_line_key ON legacy_credit_sale_item (legacy_sale_id, line) WHERE deleted_at IS NULL;
CREATE INDEX legacy_credit_sale_item_economic_group_id_idx ON legacy_credit_sale_item (economic_group_id);
CREATE INDEX legacy_credit_sale_item_product_idx ON legacy_credit_sale_item (product_id);
CALL app.apply_table_standard('public.legacy_credit_sale_item');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON legacy_credit_sale_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'legacy_sale_id', 'line', 'product_id', 'legacy_product_code', 'quantity', 'unit_price', 'total', 'deleted_at'
  );
CREATE POLICY legacy_credit_sale_item_select ON legacy_credit_sale_item FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_legacy_credit_sale_item WITH (security_invoker = true) AS
  SELECT * FROM legacy_credit_sale_item WHERE deleted_at IS NULL;

-- A parcela vem da venda daqui (com o pagamento) ou da venda do sistema anterior.
ALTER TABLE credit_installment ALTER COLUMN sale_id DROP NOT NULL;
ALTER TABLE credit_installment ALTER COLUMN sale_payment_id DROP NOT NULL;
ALTER TABLE credit_installment ADD COLUMN legacy_sale_id uuid REFERENCES legacy_credit_sale (id);
ALTER TABLE credit_installment ADD CONSTRAINT credit_installment_source_check CHECK (
  (sale_id IS NOT NULL AND sale_payment_id IS NOT NULL AND legacy_sale_id IS NULL)
  OR (sale_id IS NULL AND sale_payment_id IS NULL AND legacy_sale_id IS NOT NULL)
);
CREATE UNIQUE INDEX credit_installment_legacy_sale_key ON credit_installment (legacy_sale_id, number)
  WHERE legacy_sale_id IS NOT NULL AND deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON credit_installment;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_installment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'sale_id', 'sale_payment_id', 'legacy_sale_id', 'branch_id', 'dependent_id', 'number',
    'due_date', 'amount', 'deleted_at'
  );

CREATE OR REPLACE FUNCTION app.validate_credit_installment() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.credit_account a WHERE a.id = NEW.account_id AND a.economic_group_id = NEW.economic_group_id)
     OR (NEW.legacy_sale_id IS NULL AND NOT EXISTS (
       SELECT 1 FROM public.sale_payment p JOIN public.sale s ON s.id = p.sale_id
        WHERE p.id = NEW.sale_payment_id AND p.method = 'store_credit' AND s.id = NEW.sale_id
          AND s.economic_group_id = NEW.economic_group_id
     ))
     OR (NEW.legacy_sale_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.legacy_credit_sale l
        WHERE l.id = NEW.legacy_sale_id AND l.economic_group_id = NEW.economic_group_id AND l.branch_id = NEW.branch_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Parcela fora da conta ou da venda.';
  END IF;
  RETURN NEW;
END;
$$;

-- Parcelas em aberto: sale_id é a venda daqui ou a do sistema anterior (o PDV só agrupa por ele).
CREATE OR REPLACE FUNCTION app.credit_states(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', i.id, 'sale_id', COALESCE(i.sale_id, i.legacy_sale_id), 'number', i.number, 'due_date', i.due_date,
           'amount', i.amount,
           'principal_open', i.amount - COALESCE(paid.principal, 0),
           'fee_base', i.amount - COALESCE(paid.principal_by_due, 0),
           'fee_paid', COALESCE(paid.fee, 0),
           'interest_open', COALESCE(last_accrual.interest_open_after, 0),
           'accrued_until', COALESCE(last_accrual.accrued_on, i.due_date)
         ) ORDER BY i.due_date, i.number, i.id), '[]'::jsonb)
    FROM public.credit_installment i
    LEFT JOIN LATERAL (
      SELECT pg_catalog.sum(al.principal) AS principal,
             pg_catalog.sum(al.principal) FILTER (WHERE al.received_on <= i.due_date) AS principal_by_due,
             pg_catalog.sum(al.fee) AS fee
        FROM public.credit_allocation al WHERE al.installment_id = i.id AND al.deleted_at IS NULL
    ) paid ON true
    LEFT JOIN LATERAL (
      SELECT al.accrued_on, al.interest_open_after
        FROM public.credit_allocation al
       WHERE al.installment_id = i.id AND al.accrued_on IS NOT NULL AND al.deleted_at IS NULL
       ORDER BY al.accrued_on DESC, al.created_at DESC, al.id DESC
       LIMIT 1
    ) last_accrual ON true
   WHERE i.account_id = p_account_id AND i.deleted_at IS NULL
     AND i.amount - COALESCE(paid.principal, 0) > 0
$$;

-- Vendas com parcela em aberto, com os produtos; as do sistema anterior com o código "NF 1234".
CREATE OR REPLACE FUNCTION app.credit_open_sales(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH open_ids AS (
    SELECT DISTINCT (st ->> 'sale_id')::uuid AS id FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account_id)) st
  ),
  sales AS (
    SELECT s.id, s.code, s.sold_at, b.name AS branch_name,
           (SELECT pg_catalog.count(*) FROM public.credit_installment ci
             WHERE ci.sale_id = s.id AND ci.account_id = p_account_id AND ci.deleted_at IS NULL) AS installment_count,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'line', si.line, 'product_id', si.product_id, 'name', p.display_name,
                      'quantity', si.quantity, 'total', si.total) ORDER BY si.line)
               FROM public.sale_item si JOIN public.product p ON p.id = si.product_id
              WHERE si.sale_id = s.id AND si.deleted_at IS NULL), '[]'::jsonb) AS items
      FROM public.sale s
      JOIN public.branch b ON b.id = s.branch_id
     WHERE s.id IN (SELECT id FROM open_ids)
    UNION ALL
    SELECT l.id, 'NF ' || l.note_number, l.issued_at, b.name, 1,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'line', li.line, 'product_id', li.product_id,
                      'name', COALESCE(p.display_name, 'Produto do sistema anterior (código ' || li.legacy_product_code || ')'),
                      'quantity', li.quantity, 'total', li.total) ORDER BY li.line)
               FROM public.legacy_credit_sale_item li LEFT JOIN public.product p ON p.id = li.product_id
              WHERE li.legacy_sale_id = l.id AND li.deleted_at IS NULL), '[]'::jsonb)
      FROM public.legacy_credit_sale l
      JOIN public.branch b ON b.id = l.branch_id
     WHERE l.id IN (SELECT id FROM open_ids)
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'sale_id', s.id, 'code', s.code, 'sold_at', s.sold_at, 'branch_name', s.branch_name,
           'installment_count', s.installment_count, 'items', s.items
         ) ORDER BY s.sold_at, s.id), '[]'::jsonb)
    FROM sales s
$$;

-- Crediário do cliente na retaguarda: a parcela do sistema anterior mostra a nota ("NF 1234").
CREATE OR REPLACE FUNCTION app.credit_account_detail(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN a.id IS NULL THEN pg_catalog.jsonb_build_object(
           'account', NULL,
           'can_open', EXISTS (
             SELECT 1 FROM public.branch b JOIN public.company co ON co.id = b.company_id
              WHERE co.economic_group_id = c.economic_group_id AND b.deleted_at IS NULL
                AND app.has_permission('credit.manage', b.id)),
           'suggested_limits', (
             SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'branch_id', b.id, 'branch_name', b.name,
                      'suggested_limit', app.credit_suggested_limit(c.id, b.id)) ORDER BY b.name), '[]'::jsonb)
               FROM public.branch b JOIN public.company co ON co.id = b.company_id
              WHERE co.economic_group_id = c.economic_group_id AND b.deleted_at IS NULL
                AND app.has_permission('credit.manage', b.id))
         ) ELSE pg_catalog.jsonb_build_object(
           'account', pg_catalog.jsonb_build_object(
             'id', a.id, 'home_branch_id', a.home_branch_id, 'home_branch_name', hb.name, 'credit_limit', a.credit_limit,
             'status', a.status, 'terms', app.credit_terms(a), 'created_at', a.created_at),
           'can_manage', app.has_permission('credit.manage', a.home_branch_id),
           'policy', app.credit_policy_json(a.home_branch_id),
           'summary', app.credit_summary(a, app.credit_today()),
           'suggested_limit', app.credit_suggested_limit(c.id, a.home_branch_id),
           'installments', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', i.id, 'sale_id', COALESCE(i.sale_id, i.legacy_sale_id), 'legacy', i.legacy_sale_id IS NOT NULL,
                      'sale_code', COALESCE(s.code, 'NF ' || l.note_number), 'sold_at', COALESCE(s.sold_at, l.issued_at),
                      'branch_name', ib.name,
                      'dependent_name', d.name, 'number', i.number,
                      'count', CASE WHEN i.sale_payment_id IS NULL THEN 1 ELSE (
                                 SELECT pg_catalog.count(*) FROM public.credit_installment x
                                  WHERE x.sale_payment_id = i.sale_payment_id AND x.deleted_at IS NULL) END,
                      'due_date', i.due_date, 'amount', i.amount,
                      'paid_principal', COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al
                                                   WHERE al.installment_id = i.id AND al.deleted_at IS NULL), 0),
                      'paid_charges', COALESCE((SELECT pg_catalog.sum(al.fee + al.interest) FROM public.credit_allocation al
                                                 WHERE al.installment_id = i.id AND al.deleted_at IS NULL), 0),
                      'position', (
                        SELECT app.credit_position(st.value, app.credit_today(), app.credit_policy_json(a.home_branch_id))
                          FROM pg_catalog.jsonb_array_elements(app.credit_states(a.id)) st
                         WHERE (st.value ->> 'id')::uuid = i.id)
                    ) ORDER BY i.due_date, COALESCE(s.sold_at, l.issued_at), i.number)
               FROM public.credit_installment i
               LEFT JOIN public.sale s ON s.id = i.sale_id
               LEFT JOIN public.legacy_credit_sale l ON l.id = i.legacy_sale_id
               JOIN public.branch ib ON ib.id = i.branch_id
               LEFT JOIN public.customer_dependent d ON d.id = i.dependent_id
              WHERE i.account_id = a.id AND i.deleted_at IS NULL
           ), '[]'::jsonb),
           'payments', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'received_at', p.received_at, 'branch_name', pb.name, 'received_by_name', ru.name,
                      'method', p.method, 'amount', p.amount, 'excess', p.excess,
                      'fee', COALESCE((SELECT pg_catalog.sum(al.fee) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'interest', COALESCE((SELECT pg_catalog.sum(al.interest) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'principal', COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0)
                    ) ORDER BY p.received_at DESC, p.id DESC)
               FROM public.credit_payment p
               JOIN public.branch pb ON pb.id = p.branch_id
               JOIN public.user_account ru ON ru.id = p.received_by
              WHERE p.account_id = a.id AND p.deleted_at IS NULL
           ), '[]'::jsonb),
           'events', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'kind', e.kind, 'old_limit', e.old_limit, 'new_limit', e.new_limit, 'suggested_limit', e.suggested_limit,
                      'detail', e.detail, 'reason', e.reason, 'changed_by_name', eu.name, 'created_at', e.created_at
                    ) ORDER BY e.created_at DESC, e.id DESC)
               FROM public.credit_account_event e JOIN public.user_account eu ON eu.id = e.changed_by
              WHERE e.account_id = a.id AND e.deleted_at IS NULL
           ), '[]'::jsonb),
           'dependents', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', d.id, 'name', d.name, 'relationship', d.relationship, 'credit_allowed', d.credit_allowed
                    ) ORDER BY d.name, d.id)
               FROM public.customer_dependent d WHERE d.customer_id = c.id AND d.deleted_at IS NULL
           ), '[]'::jsonb)
         ) END
    FROM public.customer c
    LEFT JOIN public.credit_account a
      ON a.customer_id = c.id AND a.deleted_at IS NULL AND app.has_permission('credit.view', a.home_branch_id)
    LEFT JOIN public.branch hb ON hb.id = a.home_branch_id
   WHERE c.id = p_customer_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
$$;

-- CPF/CNPJ do arquivo: só os dígitos; o que perdeu os zeros da frente volta a ter 11 ou 14.
CREATE FUNCTION app.credit_import_document(p_value text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN d = '' THEN NULL
    WHEN pg_catalog.length(d) <= 11 THEN pg_catalog.lpad(d, 11, '0')
    WHEN pg_catalog.length(d) <= 14 THEN pg_catalog.lpad(d, 14, '0')
  END
    FROM (SELECT pg_catalog.regexp_replace(COALESCE(p_value, ''), '[^0-9]', '', 'g') AS d) x
$$;

CREATE FUNCTION app.credit_import_valid_document(p_document text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE pg_catalog.length(p_document)
    WHEN 11 THEN app.is_valid_cpf(p_document)
    WHEN 14 THEN app.is_valid_cnpj(p_document)
    ELSE false
  END
$$;

-- Cliente pelo documento: o cadastrado no grupo ou um novo, com o nome e o nascimento do arquivo.
CREATE FUNCTION app.credit_import_find_or_create(
  p_group_id uuid, p_document text, p_name text, p_birth_date date, OUT customer_id uuid, OUT created boolean
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  SELECT c.id INTO customer_id FROM public.customer c
   WHERE c.economic_group_id = p_group_id AND c.document = p_document AND c.deleted_at IS NULL;
  created := customer_id IS NULL;
  IF created THEN
    INSERT INTO public.customer (economic_group_id, person_type, document, name, birth_date)
    VALUES (p_group_id, CASE pg_catalog.length(p_document) WHEN 11 THEN 'individual' ELSE 'company' END, p_document,
            pg_catalog.left(pg_catalog.btrim(p_name), 150),
            CASE WHEN pg_catalog.length(p_document) = 11 AND p_birth_date >= DATE '1900-01-02' AND p_birth_date <= app.local_today()
                 THEN p_birth_date END)
    RETURNING id INTO customer_id;
  END IF;
END;
$$;

-- Importação. p_rows: uma linha por produto, já lida pela API:
--   {line, branch_cnpj, customer_code, name, document, birth_date, issued_at, product_code, quantity,
--    unit_price, total, note, due_date}
-- p_choices: {"<customer_code>": {"customer_id": "..."} | {"document": "..."}} para os clientes sem
-- CPF válido no arquivo (ou para trocar o cliente achado).
-- Com p_apply = false é a prévia: faz tudo e desfaz no final. Sem escolha para um cliente, a prévia
-- mostra "choose" e pula as notas dele; a importação recusa (FA338).
CREATE FUNCTION app.import_credit(p_rows jsonb, p_choices jsonb, p_apply boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_user uuid := app.current_user_id();
  v_branch public.branch;
  v_cnpjs text[];
  v_customer record;
  v_note record;
  v_choice jsonb;
  v_document text;
  v_customer_id uuid;
  v_status text;
  v_created boolean;
  v_account uuid;
  v_sale uuid;
  v_customers jsonb := '[]'::jsonb;
  v_resolved jsonb := '{}'::jsonb;
  v_notes_new integer := 0;
  v_notes_existing integer := 0;
  v_amount_new numeric := 0;
  v_customers_created integer := 0;
  v_accounts_opened integer := 0;
  v_unresolved integer := 0;
  v_unknown jsonb;
  v_result jsonb;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 20000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Arquivo vazio ou com mais de 20.000 linhas.';
  END IF;
  IF p_choices IS NOT NULL AND pg_catalog.jsonb_typeof(p_choices) <> 'object' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Escolhas fora do formato.';
  END IF;

  -- Uma filial por arquivo, do grupo e com a permissão.
  SELECT pg_catalog.array_agg(DISTINCT pg_catalog.regexp_replace(COALESCE(r ->> 'branch_cnpj', ''), '[^0-9]', '', 'g'))
    INTO v_cnpjs FROM pg_catalog.jsonb_array_elements(p_rows) r;
  IF pg_catalog.cardinality(v_cnpjs) <> 1 THEN
    RAISE EXCEPTION 'O arquivo precisa ser de uma filial só, que exista neste grupo.'
      USING ERRCODE = 'FA339', DETAIL = pg_catalog.format('%s CNPJs no arquivo.', pg_catalog.cardinality(v_cnpjs));
  END IF;
  SELECT b.* INTO v_branch FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.cnpj = v_cnpjs[1] AND b.deleted_at IS NULL AND c.economic_group_id = v_group;
  IF v_branch.id IS NULL THEN
    RAISE EXCEPTION 'O arquivo precisa ser de uma filial só, que exista neste grupo.'
      USING ERRCODE = 'FA339', DETAIL = 'CNPJ do arquivo fora do grupo.';
  END IF;
  PERFORM app.require_branch_permission('credit.import', v_branch.id);

  -- As linhas, conferidas (tipos e conta do item).
  CREATE TEMP TABLE credit_import_row ON COMMIT DROP AS
  SELECT (r ->> 'line')::integer AS line,
         pg_catalog.btrim(r ->> 'customer_code') AS customer_code,
         pg_catalog.btrim(r ->> 'name') AS name,
         app.credit_import_document(r ->> 'document') AS document,
         (r ->> 'birth_date')::date AS birth_date,
         (r ->> 'issued_at')::timestamptz AS issued_at,
         pg_catalog.btrim(r ->> 'product_code') AS product_code,
         (r ->> 'quantity')::numeric AS quantity,
         (r ->> 'unit_price')::numeric AS unit_price,
         (r ->> 'total')::numeric AS total,
         pg_catalog.btrim(r ->> 'note') AS note,
         (r ->> 'due_date')::date AS due_date
    FROM pg_catalog.jsonb_array_elements(p_rows) r;
  IF EXISTS (
    SELECT 1 FROM credit_import_row
     WHERE COALESCE(customer_code, '') = '' OR COALESCE(name, '') = '' OR COALESCE(product_code, '') = ''
        OR COALESCE(note, '') = '' OR issued_at IS NULL OR due_date IS NULL
        OR quantity IS NULL OR quantity <= 0 OR unit_price IS NULL OR unit_price < 0 OR total IS NULL OR total < 0
  ) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Linha sem dado obrigatório.';
  END IF;
  -- Uma nota é de um cliente, numa data, com um vencimento.
  IF EXISTS (
    SELECT 1 FROM credit_import_row GROUP BY note
    HAVING pg_catalog.count(DISTINCT customer_code) > 1 OR pg_catalog.count(DISTINCT issued_at::date) > 1
        OR pg_catalog.count(DISTINCT due_date) > 1
  ) THEN
    RAISE EXCEPTION 'Uma nota do arquivo tem cliente, data de emissão ou vencimento diferentes entre as linhas.'
      USING ERRCODE = 'FA340',
            DETAIL = (SELECT pg_catalog.format('Nota %s.', note) FROM credit_import_row GROUP BY note
                      HAVING pg_catalog.count(DISTINCT customer_code) > 1 OR pg_catalog.count(DISTINCT issued_at::date) > 1
                          OR pg_catalog.count(DISTINCT due_date) > 1
                      ORDER BY note LIMIT 1);
  END IF;

  -- Produtos que não estão no cadastro pelo código antigo (entram como "Produto do sistema anterior").
  SELECT COALESCE(pg_catalog.jsonb_agg(x.product_code ORDER BY x.product_code), '[]'::jsonb) INTO v_unknown
    FROM (SELECT DISTINCT r.product_code FROM credit_import_row r
           WHERE NOT EXISTS (SELECT 1 FROM public.product p
                              WHERE p.economic_group_id = v_group AND p.legacy_code = r.product_code AND p.deleted_at IS NULL)) x;

  BEGIN
    -- Clientes.
    FOR v_customer IN
      SELECT r.customer_code, pg_catalog.min(r.name) AS name, pg_catalog.min(r.document) AS document,
             pg_catalog.min(r.birth_date) AS birth_date, pg_catalog.count(DISTINCT r.note) AS notes,
             pg_catalog.sum(r.total) AS amount
        FROM credit_import_row r GROUP BY r.customer_code ORDER BY pg_catalog.min(r.name), r.customer_code
    LOOP
      v_customer_id := NULL;
      v_created := false;
      v_choice := p_choices -> v_customer.customer_code;
      IF v_choice ? 'customer_id' THEN
        SELECT c.id INTO v_customer_id FROM public.customer c
         WHERE c.id = (v_choice ->> 'customer_id')::uuid AND c.economic_group_id = v_group AND c.deleted_at IS NULL;
        IF v_customer_id IS NULL THEN
          RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
            USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', v_choice ->> 'customer_id');
        END IF;
        v_status := 'chosen';
      ELSIF v_choice ? 'document' THEN
        v_document := app.credit_import_document(v_choice ->> 'document');
        IF NOT COALESCE(app.credit_import_valid_document(v_document), false) THEN
          RAISE EXCEPTION 'O CPF ou CNPJ é inválido.'
            USING ERRCODE = 'FA902', DETAIL = 'Documento escolhido na prévia do crediário.';
        END IF;
        SELECT * INTO v_customer_id, v_created
          FROM app.credit_import_find_or_create(v_group, v_document, v_customer.name, v_customer.birth_date);
        v_status := 'chosen';
      ELSE
        SELECT l.customer_id INTO v_customer_id FROM public.customer_legacy_link l
          JOIN public.customer c ON c.id = l.customer_id AND c.deleted_at IS NULL
         WHERE l.economic_group_id = v_group AND l.legacy_code = v_customer.customer_code AND l.deleted_at IS NULL;
        IF v_customer_id IS NOT NULL THEN
          v_status := 'linked';
        ELSIF COALESCE(app.credit_import_valid_document(v_customer.document), false) THEN
          SELECT * INTO v_customer_id, v_created
            FROM app.credit_import_find_or_create(v_group, v_customer.document, v_customer.name, v_customer.birth_date);
          v_status := CASE WHEN v_created THEN 'created' ELSE 'found' END;
        ELSE
          v_status := 'choose';
          v_unresolved := v_unresolved + 1;
        END IF;
      END IF;
      IF v_created THEN
        v_customers_created := v_customers_created + 1;
      END IF;

      IF v_customer_id IS NOT NULL THEN
        -- Guarda (ou troca) o vínculo com o código do sistema anterior.
        UPDATE public.customer_legacy_link l SET deleted_at = pg_catalog.now()
         WHERE l.economic_group_id = v_group AND l.legacy_code = v_customer.customer_code AND l.deleted_at IS NULL
           AND l.customer_id <> v_customer_id;
        INSERT INTO public.customer_legacy_link (economic_group_id, legacy_code, customer_id)
        SELECT v_group, v_customer.customer_code, v_customer_id
         WHERE NOT EXISTS (SELECT 1 FROM public.customer_legacy_link l
                            WHERE l.economic_group_id = v_group AND l.legacy_code = v_customer.customer_code
                              AND l.deleted_at IS NULL);
        v_resolved := v_resolved || pg_catalog.jsonb_build_object(v_customer.customer_code, v_customer_id);
      END IF;

      v_customers := v_customers || pg_catalog.jsonb_build_object(
        'customer_code', v_customer.customer_code, 'name', v_customer.name,
        'document', app.mask_document(v_customer.document),
        'document_valid', COALESCE(app.credit_import_valid_document(v_customer.document), false),
        'notes', v_customer.notes, 'amount', v_customer.amount, 'status', v_status,
        'customer_id', v_customer_id,
        'customer_name', (SELECT c.name FROM public.customer c WHERE c.id = v_customer_id),
        'customer_document', (SELECT app.mask_document(c.document) FROM public.customer c WHERE c.id = v_customer_id)
      );
    END LOOP;

    IF p_apply AND v_unresolved > 0 THEN
      RAISE EXCEPTION 'Há clientes do arquivo sem cliente escolhido.'
        USING ERRCODE = 'FA338', DETAIL = pg_catalog.format('%s cliente(s) sem escolha.', v_unresolved);
    END IF;

    -- Notas: as que já entraram (mesma filial e número) ficam como estão.
    FOR v_note IN
      SELECT r.note, pg_catalog.min(r.customer_code) AS customer_code, pg_catalog.min(r.issued_at) AS issued_at,
             pg_catalog.min(r.due_date) AS due_date, pg_catalog.sum(r.total) AS total
        FROM credit_import_row r GROUP BY r.note ORDER BY pg_catalog.min(r.issued_at), r.note
    LOOP
      IF EXISTS (SELECT 1 FROM public.legacy_credit_sale l
                  WHERE l.branch_id = v_branch.id AND l.note_number = v_note.note AND l.deleted_at IS NULL) THEN
        v_notes_existing := v_notes_existing + 1;
        CONTINUE;
      END IF;
      v_customer_id := (v_resolved ->> v_note.customer_code)::uuid;
      IF v_customer_id IS NULL OR v_note.total <= 0 THEN
        CONTINUE;
      END IF;

      SELECT a.id INTO v_account FROM public.credit_account a WHERE a.customer_id = v_customer_id AND a.deleted_at IS NULL;
      IF v_account IS NULL THEN
        -- Conta nova com limite zero: o cliente só paga até a loja definir o limite.
        INSERT INTO public.credit_account (economic_group_id, customer_id, home_branch_id, credit_limit)
        VALUES (v_group, v_customer_id, v_branch.id, 0)
        RETURNING id INTO v_account;
        INSERT INTO public.credit_account_event (economic_group_id, account_id, kind, new_limit, suggested_limit, reason, changed_by)
        VALUES (v_group, v_account, 'opened', 0, app.credit_suggested_limit(v_customer_id, v_branch.id),
                'Importação do crediário do sistema anterior', v_user);
        v_accounts_opened := v_accounts_opened + 1;
      END IF;

      INSERT INTO public.legacy_credit_sale (
        economic_group_id, branch_id, customer_id, note_number, legacy_customer_code, issued_at, due_date, total, imported_by
      ) VALUES (
        v_group, v_branch.id, v_customer_id, v_note.note, v_note.customer_code, v_note.issued_at, v_note.due_date,
        v_note.total, v_user
      ) RETURNING id INTO v_sale;
      INSERT INTO public.legacy_credit_sale_item (
        economic_group_id, legacy_sale_id, line, product_id, legacy_product_code, quantity, unit_price, total
      )
      SELECT v_group, v_sale, pg_catalog.row_number() OVER (ORDER BY r.line), p.id, r.product_code, r.quantity, r.unit_price, r.total
        FROM credit_import_row r
        LEFT JOIN public.product p ON p.economic_group_id = v_group AND p.legacy_code = r.product_code AND p.deleted_at IS NULL
       WHERE r.note = v_note.note;
      INSERT INTO public.credit_installment (economic_group_id, account_id, legacy_sale_id, branch_id, number, due_date, amount)
      VALUES (v_group, v_account, v_sale, v_branch.id, 1, v_note.due_date, v_note.total);

      v_notes_new := v_notes_new + 1;
      v_amount_new := v_amount_new + v_note.total;
    END LOOP;

    v_result := pg_catalog.jsonb_build_object(
      'applied', p_apply, 'branch_id', v_branch.id, 'branch_name', v_branch.name,
      'lines', pg_catalog.jsonb_array_length(p_rows),
      'notes', (SELECT pg_catalog.count(DISTINCT note) FROM credit_import_row),
      'notes_new', v_notes_new, 'notes_existing', v_notes_existing, 'amount_new', v_amount_new,
      'amount_total', (SELECT pg_catalog.sum(total) FROM credit_import_row),
      'issued_from', (SELECT pg_catalog.min(issued_at) FROM credit_import_row),
      'issued_to', (SELECT pg_catalog.max(issued_at) FROM credit_import_row),
      'customers_created', v_customers_created, 'accounts_opened', v_accounts_opened, 'unresolved', v_unresolved,
      'unknown_products', pg_catalog.jsonb_array_length(v_unknown),
      'unknown_product_codes', (SELECT COALESCE(pg_catalog.jsonb_agg(e), '[]'::jsonb)
                                  FROM (SELECT e FROM pg_catalog.jsonb_array_elements(v_unknown) e LIMIT 50) x),
      'customers', v_customers
    );
    IF NOT p_apply THEN
      -- Só a prévia: desfaz o que foi gravado. Sinal interno, capturado logo abaixo.
      RAISE EXCEPTION SQLSTATE 'ZZPRV';
    END IF;
  EXCEPTION WHEN SQLSTATE 'ZZPRV' THEN
    NULL;
  END;
  DROP TABLE credit_import_row;
  RETURN v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON customer_legacy_link, v_customer_legacy_link, legacy_credit_sale, v_legacy_credit_sale,
  legacy_credit_sale_item, v_legacy_credit_sale_item TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.import_credit(jsonb, jsonb, boolean) TO farmaerp_app;
