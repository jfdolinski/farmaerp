-- Up Migration

-- Código de barras de pagamento nos títulos a pagar (pedido de 27/12/2026), opcional. O operador lê o
-- código (44 números) ou digita a linha digitável (47 no boleto de banco, 48 na conta de consumo ou
-- guia); o banco confere os dígitos e guarda sempre os 44, para o mesmo boleto não entrar duas vezes.
-- Fontes: Carta-Circular 2926 do Banco Central (boleto) e Layout Padrão de Arrecadação/Recebimento da
-- FEBRABAN, versão 08 (contas e guias, que começam com 8).

ALTER TABLE purchase_payable
  ADD COLUMN barcode text CONSTRAINT purchase_payable_barcode_check CHECK (barcode ~ '^[0-9]{44}$');
-- Vale entre os títulos ativos; o que volta (mescla desfeita, entrada refeita) também passa por aqui.
CREATE UNIQUE INDEX purchase_payable_barcode_key ON purchase_payable (economic_group_id, barcode)
  WHERE deleted_at IS NULL AND barcode IS NOT NULL;
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;

-- Módulo 10: pesos 2 e 1 da direita para a esquerda, somando os algarismos de cada produto.
CREATE FUNCTION app.payment_mod10(p_digits text) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT ((10 - pg_catalog.sum(x.product / 10 + x.product % 10) % 10) % 10)::integer
    FROM (SELECT pg_catalog.substr(p_digits, i, 1)::integer * CASE WHEN (pg_catalog.length(p_digits) - i) % 2 = 0 THEN 2 ELSE 1 END AS product
            FROM pg_catalog.generate_series(1, pg_catalog.length(p_digits)) i) x
$$;

-- Resto do módulo 11: pesos de 2 a 9 da direita para a esquerda. O dígito é 11 − resto, mas os restos
-- 0, 1 e 10 mudam: no boleto de banco viram 1; na conta de consumo, 0, 0 e 1.
CREATE FUNCTION app.payment_mod11_rest(p_digits text) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT (pg_catalog.sum(pg_catalog.substr(p_digits, i, 1)::integer * (2 + (pg_catalog.length(p_digits) - i) % 8)) % 11)::integer
    FROM pg_catalog.generate_series(1, pg_catalog.length(p_digits)) i
$$;

-- Dígito das contas de consumo e guias: módulo 10 com o identificador 6 ou 7; módulo 11 com 8 ou 9.
CREATE FUNCTION app.payment_utility_digit(p_digits text, p_identifier text) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_identifier IN ('6', '7') THEN app.payment_mod10(p_digits)
              WHEN p_identifier IN ('8', '9') THEN
                CASE WHEN app.payment_mod11_rest(p_digits) IN (0, 1) THEN 0 ELSE 11 - app.payment_mod11_rest(p_digits) END END
$$;

-- O código lido ou digitado nos 44 números do código de barras; nulo quando não é um código válido.
CREATE FUNCTION app.payment_barcode(p_code text) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v_digits text;
  v_code text;
  v_rest text;
  v_mod integer;
BEGIN
  -- Só números e os separadores da linha digitável.
  IF p_code IS NULL OR p_code !~ '^[0-9 .-]{44,80}$' THEN
    RETURN NULL;
  END IF;
  v_digits := pg_catalog.regexp_replace(p_code, '[^0-9]', '', 'g');
  IF pg_catalog.length(v_digits) = 44 THEN
    v_code := v_digits;
  ELSIF pg_catalog.length(v_digits) = 47 THEN
    -- Três campos com o próprio dígito; depois o dígito geral, o fator do vencimento e o valor.
    IF app.payment_mod10(pg_catalog.substr(v_digits, 1, 9)) <> pg_catalog.substr(v_digits, 10, 1)::integer
       OR app.payment_mod10(pg_catalog.substr(v_digits, 11, 10)) <> pg_catalog.substr(v_digits, 21, 1)::integer
       OR app.payment_mod10(pg_catalog.substr(v_digits, 22, 10)) <> pg_catalog.substr(v_digits, 32, 1)::integer THEN
      RETURN NULL;
    END IF;
    v_code := pg_catalog.substr(v_digits, 1, 4) || pg_catalog.substr(v_digits, 33, 15) || pg_catalog.substr(v_digits, 5, 5)
              || pg_catalog.substr(v_digits, 11, 10) || pg_catalog.substr(v_digits, 22, 10);
  ELSIF pg_catalog.length(v_digits) = 48 AND pg_catalog.substr(v_digits, 1, 1) = '8' THEN
    -- Quatro blocos de 11 números, cada um com o próprio dígito.
    FOR i IN 0..3 LOOP
      IF app.payment_utility_digit(pg_catalog.substr(v_digits, i * 12 + 1, 11), pg_catalog.substr(v_digits, 3, 1))
         IS DISTINCT FROM pg_catalog.substr(v_digits, i * 12 + 12, 1)::integer THEN
        RETURN NULL;
      END IF;
      v_code := COALESCE(v_code, '') || pg_catalog.substr(v_digits, i * 12 + 1, 11);
    END LOOP;
  ELSE
    RETURN NULL;
  END IF;

  -- Dígito geral, que fica na posição 5 do boleto e na 4 das contas de consumo.
  IF pg_catalog.substr(v_code, 1, 1) = '8' THEN
    v_rest := pg_catalog.substr(v_code, 1, 3) || pg_catalog.substr(v_code, 5);
    IF app.payment_utility_digit(v_rest, pg_catalog.substr(v_code, 3, 1)) IS DISTINCT FROM pg_catalog.substr(v_code, 4, 1)::integer THEN
      RETURN NULL;
    END IF;
  ELSE
    v_mod := app.payment_mod11_rest(pg_catalog.substr(v_code, 1, 4) || pg_catalog.substr(v_code, 6));
    IF pg_catalog.substr(v_code, 1, 3) = '000' OR pg_catalog.substr(v_code, 4, 1) <> '9'
       OR pg_catalog.substr(v_code, 5, 1)::integer <> (CASE WHEN v_mod IN (0, 1, 10) THEN 1 ELSE 11 - v_mod END) THEN
      RETURN NULL;
    END IF;
  END IF;
  RETURN v_code;
END;
$$;

-- Linha digitável dos 44 números, como os aplicativos dos bancos pedem.
CREATE FUNCTION app.payment_barcode_line(p_barcode text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_barcode IS NULL THEN NULL
    WHEN pg_catalog.substr(p_barcode, 1, 1) = '8' THEN (
      SELECT pg_catalog.string_agg(b.block || '-' || app.payment_utility_digit(b.block, pg_catalog.substr(p_barcode, 3, 1))::text, ' ' ORDER BY b.i)
        FROM (SELECT i, pg_catalog.substr(p_barcode, i * 11 + 1, 11) AS block FROM pg_catalog.generate_series(0, 3) i) b)
    ELSE (
      SELECT pg_catalog.substr(f.a, 1, 5) || '.' || pg_catalog.substr(f.a, 6) || app.payment_mod10(f.a)::text || ' '
             || pg_catalog.substr(f.b, 1, 5) || '.' || pg_catalog.substr(f.b, 6) || app.payment_mod10(f.b)::text || ' '
             || pg_catalog.substr(f.c, 1, 5) || '.' || pg_catalog.substr(f.c, 6) || app.payment_mod10(f.c)::text || ' '
             || pg_catalog.substr(p_barcode, 5, 1) || ' ' || pg_catalog.substr(p_barcode, 6, 14)
        FROM (SELECT pg_catalog.substr(p_barcode, 1, 4) || pg_catalog.substr(p_barcode, 20, 5) AS a,
                     pg_catalog.substr(p_barcode, 25, 10) AS b, pg_catalog.substr(p_barcode, 35, 10) AS c) f) END
$$;

-- O que o código traz: {kind: boleto|utility, bank, amount, due_date, segment, company}. O que não vier
-- no código fica nulo. O nome e o CNPJ de quem cobra não vêm em nenhum dos dois.
CREATE FUNCTION app.payment_barcode_data(p_barcode text) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_today date := app.local_today();
  v_factor integer;
  v_amount numeric;
  v_due date;
  v_company text;
  v_text text;
BEGIN
  IF p_barcode IS NULL THEN
    RETURN NULL;
  END IF;
  IF pg_catalog.substr(p_barcode, 1, 1) <> '8' THEN
    v_factor := pg_catalog.substr(p_barcode, 6, 4)::integer;
    v_amount := NULLIF(pg_catalog.substr(p_barcode, 10, 10)::numeric / 100, 0);
    -- Dias desde 07/10/1997; depois do 9999 (21/02/2025) o fator voltou ao 1000. Das duas datas possíveis,
    -- vale a que está na janela de pagamento: até 3.000 dias para trás e 5.500 para a frente.
    IF v_factor >= 1000 THEN
      SELECT x.d INTO v_due FROM (VALUES (DATE '1997-10-07' + v_factor), (DATE '2025-02-22' + v_factor - 1000)) AS x(d)
       WHERE x.d BETWEEN v_today - 3000 AND v_today + 5500 LIMIT 1;
    END IF;
    RETURN pg_catalog.jsonb_build_object('kind', 'boleto', 'bank', pg_catalog.substr(p_barcode, 1, 3), 'amount', v_amount, 'due_date', v_due,
                                         'segment', NULL, 'company', NULL);
  END IF;
  -- Só os identificadores 6 e 8 trazem o valor em reais.
  IF pg_catalog.substr(p_barcode, 3, 1) IN ('6', '8') THEN
    v_amount := NULLIF(pg_catalog.substr(p_barcode, 5, 11)::numeric / 100, 0);
  END IF;
  -- O segmento 6 identifica a empresa pela raiz do CNPJ; os outros, pelo código de 4 números.
  v_company := pg_catalog.substr(p_barcode, 16, CASE WHEN pg_catalog.substr(p_barcode, 2, 1) = '6' THEN 8 ELSE 4 END);
  -- O vencimento é opcional: quando vem, abre o campo livre como aaaammdd. Só vale data próxima.
  v_text := pg_catalog.substr(p_barcode, 16 + pg_catalog.length(v_company), 8);
  IF v_text ~ '^20[0-9]{2}(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])$' THEN
    v_due := pg_catalog.make_date(pg_catalog.substr(v_text, 1, 4)::integer, pg_catalog.substr(v_text, 5, 2)::integer, 1)
             + pg_catalog.substr(v_text, 7, 2)::integer - 1;
    IF pg_catalog.to_char(v_due, 'YYYYMMDD') <> v_text OR v_due NOT BETWEEN v_today - 365 AND v_today + 365 THEN
      v_due := NULL;
    END IF;
  END IF;
  RETURN pg_catalog.jsonb_build_object('kind', 'utility', 'bank', NULL, 'amount', v_amount, 'due_date', v_due,
                                       'segment', pg_catalog.substr(p_barcode, 2, 1), 'company', v_company);
END;
$$;

-- Leitura do código na tela: o que ele traz, a linha digitável, o título que já o usa (com os dados só
-- se a pessoa vê a filial dele) e, nas contas de consumo, o fornecedor e o tipo da última vez.
CREATE FUNCTION app.read_payment_code(p_code text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_barcode text;
  v_data jsonb;
BEGIN
  IF v_group IS NULL OR (pg_catalog.cardinality(app.permitted_branch_ids('expenses.manage')) = 0
     AND pg_catalog.cardinality(app.permitted_branch_ids('payables.edit')) = 0
     AND pg_catalog.cardinality(app.permitted_branch_ids('purchases.post')) = 0) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Leitura do código de barras do boleto.';
  END IF;
  v_barcode := app.payment_barcode(p_code);
  IF v_barcode IS NULL THEN
    RAISE EXCEPTION 'O código de barras do boleto não confere.' USING ERRCODE = 'FA443', DETAIL = 'Leitura na tela.';
  END IF;
  v_data := app.payment_barcode_data(v_barcode);
  RETURN v_data || pg_catalog.jsonb_build_object(
    'barcode', v_barcode, 'line', app.payment_barcode_line(v_barcode),
    'used_by', (
      SELECT CASE WHEN p.branch_id = ANY (app.allowed_branch_ids()) THEN pg_catalog.jsonb_build_object(
               'id', p.id, 'branch_name', b.name, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', p.status,
               'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name))
             ELSE '{}'::jsonb END
        FROM public.purchase_payable p
        JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.supplier s ON s.id = p.supplier_id
       WHERE p.economic_group_id = v_group AND p.barcode = v_barcode AND p.deleted_at IS NULL),
    'suggestion', CASE WHEN v_data ->> 'kind' = 'utility' THEN (
      SELECT pg_catalog.jsonb_build_object('supplier_id', e.supplier_id, 'type_id', e.type_id)
        FROM public.purchase_payable p
        JOIN public.expense e ON e.id = p.expense_id
        JOIN public.supplier s ON s.id = e.supplier_id AND s.deleted_at IS NULL
       WHERE p.economic_group_id = v_group AND p.barcode IS NOT NULL AND pg_catalog.substr(p.barcode, 1, 2) = '8' || (v_data ->> 'segment')
         AND pg_catalog.substr(p.barcode, 16, pg_catalog.length(v_data ->> 'company')) = v_data ->> 'company'
       ORDER BY p.created_at DESC, p.id DESC LIMIT 1) END);
END;
$$;

-- Lançamento (0351), agora com o código de barras de cada parcela (barcode).
CREATE OR REPLACE FUNCTION app.create_expense(p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_branch uuid;
  v_type uuid;
  v_supplier uuid;
  v_competence date;
  v_amount numeric;
  v_description text := NULLIF(pg_catalog.btrim(d ->> 'description'), '');
  v_document text := NULLIF(pg_catalog.btrim(d ->> 'document'), '');
  v_installments jsonb := d -> 'installments';
  v_allocations jsonb := d -> 'allocations';
  v_paid jsonb := d -> 'paid';
  v_total numeric;
  v_percent numeric;
  v_id uuid;
  v_title record;
BEGIN
  BEGIN
    v_branch := (d ->> 'branch')::uuid;
    v_type := (d ->> 'type')::uuid;
    v_supplier := (d ->> 'supplier')::uuid;
    v_amount := (d ->> 'amount')::numeric;
    -- Sem competência, vale o mês do primeiro vencimento.
    IF NULLIF(d ->> 'competence', '') IS NOT NULL THEN
      IF (d ->> 'competence') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
        RAISE EXCEPTION 'competência';
      END IF;
      v_competence := ((d ->> 'competence') || '-01')::date;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial, tipo, fornecedor, valor ou competência.';
  END;
  IF v_branch IS NULL OR v_group IS NULL OR app.branch_group(v_branch) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.manage', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_branch);
  END IF;
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_competence < DATE '2000-01-01' OR v_competence > v_today + 7300
     OR pg_catalog.length(v_description) > 200 OR pg_catalog.length(v_document) > 60 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor, competência, descrição ou documento.';
  END IF;
  IF v_type IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.expense_type t
        WHERE t.id = v_type AND t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.is_active) THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Tipo de despesa inexistente ou desativado.';
  END IF;
  IF v_supplier IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.supplier s WHERE s.id = v_supplier AND s.economic_group_id = v_group AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Fornecedor fora do cadastro.';
  END IF;

  -- Parcelas: de 1 a 120, cada uma com vencimento e valor positivo de até 2 casas.
  IF v_installments IS NULL OR pg_catalog.jsonb_typeof(v_installments) <> 'array'
     OR pg_catalog.jsonb_array_length(v_installments) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Lista das parcelas.';
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_installments) t
       WHERE pg_catalog.jsonb_typeof(t) <> 'object'
          OR (t ->> 'amount') IS NULL OR (t ->> 'amount')::numeric <= 0 OR (t ->> 'amount')::numeric <> pg_catalog.round((t ->> 'amount')::numeric, 2)
          OR COALESCE(t ->> 'dueDate', '') !~ '^\d{4}-\d{2}-\d{2}$'
          OR (t ->> 'dueDate')::date NOT BETWEEN DATE '2000-01-01' AND v_today + 7300
          OR pg_catalog.length(pg_catalog.btrim(t ->> 'number')) > 60)
    THEN
      RAISE EXCEPTION 'parcelas';
    END IF;
    v_competence := COALESCE(v_competence, (SELECT pg_catalog.date_trunc('month', pg_catalog.min((t ->> 'dueDate')::date))::date
                                              FROM pg_catalog.jsonb_array_elements(v_installments) t));
    SELECT pg_catalog.sum((t ->> 'amount')::numeric) INTO v_total FROM pg_catalog.jsonb_array_elements(v_installments) t;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor, vencimento ou número de uma parcela.';
  END;
  -- Desconto, acréscimo e taxa de boleto de cada parcela (opcionais): o valor a pagar fica positivo.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_installments) t
     WHERE app.payable_adjustment(t -> 'discount') IS NULL OR app.payable_adjustment(t -> 'surcharge') IS NULL
        OR app.payable_adjustment(t -> 'bankFee') IS NULL
        OR (t ->> 'amount')::numeric - app.payable_adjustment(t -> 'discount') + app.payable_adjustment(t -> 'surcharge')
           + app.payable_adjustment(t -> 'bankFee') <= 0)
  THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.' USING ERRCODE = 'FA343', DETAIL = 'Parcela da despesa.';
  END IF;
  -- Código de barras de cada parcela (opcional): conferido, guardado em 44 números e sem repetir.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_installments) t
     WHERE NULLIF(pg_catalog.btrim(t ->> 'barcode'), '') IS NOT NULL AND app.payment_barcode(t ->> 'barcode') IS NULL)
  THEN
    RAISE EXCEPTION 'O código de barras do boleto não confere.' USING ERRCODE = 'FA443', DETAIL = 'Código de uma parcela da despesa.';
  END IF;
  IF (SELECT pg_catalog.count(c.barcode) <> pg_catalog.count(DISTINCT c.barcode)
             OR pg_catalog.bool_or(EXISTS (SELECT 1 FROM public.purchase_payable p
                                            WHERE p.economic_group_id = v_group AND p.barcode = c.barcode AND p.deleted_at IS NULL))
        FROM (SELECT app.payment_barcode(t ->> 'barcode') AS barcode FROM pg_catalog.jsonb_array_elements(v_installments) t) c) THEN
    RAISE EXCEPTION 'Este boleto já está no contas a pagar.' USING ERRCODE = 'FA444', DETAIL = 'Código de uma parcela da despesa.';
  END IF;
  IF v_total <> v_amount THEN
    RAISE EXCEPTION 'As parcelas precisam somar o valor da despesa.'
      USING ERRCODE = 'FA267', DETAIL = pg_catalog.format('Parcelas %s de %s.', v_total, v_amount);
  END IF;

  -- Rateio: sem ele, tudo na filial que paga.
  IF v_allocations IS NULL OR pg_catalog.jsonb_typeof(v_allocations) = 'null'
     OR (pg_catalog.jsonb_typeof(v_allocations) = 'array' AND pg_catalog.jsonb_array_length(v_allocations) = 0) THEN
    v_allocations := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('branch', v_branch, 'percent', 100));
  END IF;
  IF pg_catalog.jsonb_typeof(v_allocations) <> 'array' OR pg_catalog.jsonb_array_length(v_allocations) > 200 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Lista do rateio.';
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_allocations) a
       WHERE pg_catalog.jsonb_typeof(a) <> 'object'
          OR (a ->> 'percent') IS NULL OR (a ->> 'percent')::numeric <= 0 OR (a ->> 'percent')::numeric > 100
          OR (a ->> 'percent')::numeric <> pg_catalog.round((a ->> 'percent')::numeric, 2)
          OR NOT EXISTS (
            SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
             WHERE b.id = (a ->> 'branch')::uuid AND c.economic_group_id = v_group AND b.deleted_at IS NULL AND c.deleted_at IS NULL))
       OR (SELECT pg_catalog.count(DISTINCT a ->> 'branch') FROM pg_catalog.jsonb_array_elements(v_allocations) a)
          <> pg_catalog.jsonb_array_length(v_allocations)
    THEN
      RAISE EXCEPTION 'rateio';
    END IF;
    SELECT pg_catalog.sum((a ->> 'percent')::numeric) INTO v_percent FROM pg_catalog.jsonb_array_elements(v_allocations) a;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial ou percentual do rateio.';
  END;
  IF v_percent <> 100 THEN
    RAISE EXCEPTION 'O rateio entre as filiais precisa fechar o total da despesa.'
      USING ERRCODE = 'FA266', DETAIL = pg_catalog.format('Rateio somando %s%%.', v_percent);
  END IF;
  IF v_paid IS NOT NULL AND pg_catalog.jsonb_typeof(v_paid) NOT IN ('object', 'null') THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Pagamento da despesa.';
  END IF;

  INSERT INTO public.expense (economic_group_id, branch_id, type_id, supplier_id, description, document_number, competence, amount, created_by)
  VALUES (v_group, v_branch, v_type, v_supplier, v_description, v_document, v_competence, v_amount, app.current_user_id())
  RETURNING id INTO v_id;

  -- Valor de cada filial: o percentual arredondado; a última fica com a sobra.
  INSERT INTO public.expense_allocation (economic_group_id, expense_id, branch_id, percent, amount)
  SELECT v_group, v_id, a.branch_id, a.percent,
         CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
              THEN v_amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
              ELSE a.rounded END
    FROM (SELECT (x.value ->> 'branch')::uuid AS branch_id, (x.value ->> 'percent')::numeric AS percent, x.ordinality AS ord,
                 pg_catalog.round(v_amount * (x.value ->> 'percent')::numeric / 100, 2) AS rounded
            FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS x(value, ordinality)) a;

  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee, barcode)
  SELECT v_group, v_branch, v_id, v_supplier, t.ordinality,
         COALESCE(NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), v_document), (t.value ->> 'dueDate')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bankFee'),
         app.payment_barcode(t.value ->> 'barcode')
    FROM pg_catalog.jsonb_array_elements(v_installments) WITH ORDINALITY AS t(value, ordinality);

  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_group, v_branch, v_id, 'created', app.current_user_id());

  -- Nasce paga: cada parcela recebe a baixa inteira (a regra e a permissão são as da baixa).
  IF pg_catalog.jsonb_typeof(v_paid) = 'object' THEN
    FOR v_title IN SELECT p.id, p.amount_due FROM public.purchase_payable p WHERE p.expense_id = v_id AND p.deleted_at IS NULL ORDER BY p.line LOOP
      PERFORM app.pay_payable(v_title.id, pg_catalog.jsonb_build_object(
        'paidOn', v_paid ->> 'paidOn', 'principal', v_title.amount_due, 'method', v_paid ->> 'method', 'note', v_paid ->> 'note'));
    END LOOP;
  END IF;
  RETURN v_id;
END;
$$;

-- Valor confirmado da despesa (0265): o título novo leva o código quando ele é do valor novo.
CREATE OR REPLACE FUNCTION app.apply_expense_amount(p_expense public.expense, p_title public.purchase_payable, p_amount numeric, p_due date) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.expense SET amount = p_amount, amount_pending = false WHERE id = p_expense.id;
  IF p_amount = p_expense.amount AND p_due = p_title.due_date THEN
    RETURN;
  END IF;
  -- Rateio: os mesmos percentuais sobre o valor novo; a última filial fica com a sobra.
  UPDATE public.expense_allocation t SET amount = n.amount
    FROM (SELECT a.id,
                 CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
                      THEN p_amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                      ELSE a.rounded END AS amount
            FROM (SELECT x.id, pg_catalog.row_number() OVER (ORDER BY x.created_at, x.id) AS ord,
                         pg_catalog.round(p_amount * x.percent / 100, 2) AS rounded
                    FROM public.expense_allocation x WHERE x.expense_id = p_expense.id AND x.deleted_at IS NULL) a) n
   WHERE t.id = n.id AND t.amount IS DISTINCT FROM n.amount;
  -- O título não muda de valor nem de vencimento: o antigo sai e entra o novo.
  UPDATE public.purchase_payable SET deleted_at = pg_catalog.now() WHERE id = p_title.id;
  -- Desconto, acréscimo e taxa do título continuam; o desconto que zeraria o valor novo não passa.
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee, barcode)
  VALUES (p_title.economic_group_id, p_title.branch_id, p_expense.id, p_title.supplier_id, p_title.line, p_title.number, p_due, p_amount,
          CASE WHEN p_amount - p_title.discount + p_title.surcharge + p_title.bank_fee > 0 THEN p_title.discount ELSE 0 END,
          p_title.surcharge, p_title.bank_fee,
          -- O código fica se for do valor novo (ou se não traz valor); de outro valor, é de outro boleto.
          CASE WHEN COALESCE((app.payment_barcode_data(p_title.barcode) ->> 'amount')::numeric, p_amount) = p_amount THEN p_title.barcode END);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.read_payment_code(text) TO farmaerp_app;
