-- Up Migration

-- Despesas: faturas que chegam por e-mail.
--   * Cada programação pode ter o e-mail de quem manda a fatura. A leitura usa a caixa de entrada da
--     filial que paga (a mesma que importa as notas de compra).
--   * A mensagem de um remetente cadastrado vira uma fatura recebida (expense_mail), com os anexos
--     guardados (expense_mail_file) e o que deu para ler: valor, vencimento, número e impostos.
--   * Despesa sem baixa: o valor e o vencimento mudam na hora e o título acompanha; o que havia antes
--     fica na fatura recebida. Despesa com baixa (ou parcelada, ou cancelada) nunca muda: fica o
--     aviso de divergência. Sem despesa para a fatura, ela fica pendente até alguém vincular.
--   * O remetente de um e-mail pode ser forjado: por isso nada pago muda e tudo fica registrado.

ALTER TABLE expense_schedule ADD COLUMN sender_email text
  CONSTRAINT expense_schedule_sender_email_check
  CHECK (sender_email = lower(sender_email) AND length(sender_email) <= 254 AND sender_email ~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$');
CREATE INDEX expense_schedule_sender_email_idx ON expense_schedule (branch_id, sender_email) WHERE deleted_at IS NULL AND sender_email IS NOT NULL;

CREATE TABLE expense_mail (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  mail_account_id uuid NOT NULL REFERENCES branch_mail_account (id),
  uid_validity text NOT NULL,
  uid bigint NOT NULL,
  received_at timestamptz NOT NULL,
  sender_email text NOT NULL,
  expense_id uuid REFERENCES expense (id),
  -- De onde saíram o valor e o vencimento: XML da nota, boleto, conta de consumo ou nada lido.
  read_source text NOT NULL CONSTRAINT expense_mail_read_source_check CHECK (read_source IN ('xml', 'boleto', 'utility', 'none')),
  amount numeric(15, 2) CONSTRAINT expense_mail_amount_check CHECK (amount > 0),
  due_date date,
  document_number text CONSTRAINT expense_mail_document_number_check CHECK (length(document_number) <= 60),
  taxes jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT expense_mail_taxes_check CHECK (jsonb_typeof(taxes) = 'array'),
  -- updated: mudou a despesa; unchanged: conferiu com a despesa; diverged: a despesa não pode mudar
  -- e o valor é outro; unread: nada lido nos anexos; unlinked: sem despesa.
  outcome text NOT NULL DEFAULT 'unlinked'
    CONSTRAINT expense_mail_outcome_check CHECK (outcome IN ('updated', 'unchanged', 'diverged', 'unread', 'unlinked')),
  previous_amount numeric(15, 2),
  previous_due_date date,
  -- Quem conferiu o aviso (ou vinculou a fatura) e quando.
  resolved_at timestamptz,
  resolved_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT expense_mail_link_check CHECK ((outcome = 'unlinked') = (expense_id IS NULL))
);
CREATE UNIQUE INDEX expense_mail_message_key ON expense_mail (mail_account_id, uid_validity, uid) WHERE deleted_at IS NULL;
CREATE INDEX expense_mail_expense_id_idx ON expense_mail (expense_id);
CREATE INDEX expense_mail_branch_id_idx ON expense_mail (branch_id, received_at DESC);
CREATE INDEX expense_mail_economic_group_id_idx ON expense_mail (economic_group_id);
CALL app.apply_table_standard('public.expense_mail');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_mail
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'mail_account_id', 'uid_validity', 'uid', 'received_at', 'sender_email', 'read_source', 'amount',
    'due_date', 'document_number', 'taxes', 'deleted_at');
CREATE POLICY expense_mail_select ON expense_mail FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense_mail WITH (security_invoker = true) AS SELECT * FROM expense_mail WHERE deleted_at IS NULL;

CREATE TABLE expense_mail_file (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  expense_mail_id uuid NOT NULL REFERENCES expense_mail (id),
  file_name text NOT NULL CONSTRAINT expense_mail_file_file_name_check CHECK (length(file_name) BETWEEN 1 AND 200),
  kind text NOT NULL CONSTRAINT expense_mail_file_kind_check CHECK (kind IN ('xml', 'pdf', 'image', 'archive')),
  content_type text NOT NULL CONSTRAINT expense_mail_file_content_type_check CHECK (length(content_type) BETWEEN 1 AND 100),
  size integer NOT NULL CONSTRAINT expense_mail_file_size_check CHECK (size BETWEEN 1 AND 10485760),
  sha256 text NOT NULL CONSTRAINT expense_mail_file_sha256_check CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  content bytea NOT NULL,
  -- O valor da fatura saiu deste anexo.
  was_read boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX expense_mail_file_expense_mail_id_idx ON expense_mail_file (expense_mail_id);
CREATE INDEX expense_mail_file_branch_id_idx ON expense_mail_file (branch_id);
CREATE INDEX expense_mail_file_economic_group_id_idx ON expense_mail_file (economic_group_id);
CALL app.apply_table_standard('public.expense_mail_file');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_mail_file
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'expense_mail_id', 'file_name', 'kind', 'content_type', 'size', 'sha256', 'content', 'was_read', 'deleted_at');
CREATE POLICY expense_mail_file_select ON expense_mail_file FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense_mail_file WITH (security_invoker = true) AS SELECT * FROM expense_mail_file WHERE deleted_at IS NULL;

ALTER TABLE expense_event DROP CONSTRAINT expense_event_kind_check;
ALTER TABLE expense_event ADD CONSTRAINT expense_event_kind_check CHECK (kind IN ('created', 'cancelled', 'generated', 'adjusted', 'taxes', 'mail'));

-- Troca o valor e o vencimento de uma despesa de um título só e sem baixa (uso interno, já conferido):
-- o rateio segue os mesmos percentuais e o título antigo sai para entrar o novo.
CREATE FUNCTION app.apply_expense_amount(p_expense public.expense, p_title public.purchase_payable, p_amount numeric, p_due date) RETURNS void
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
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount)
  VALUES (p_title.economic_group_id, p_title.branch_id, p_expense.id, p_title.supplier_id, p_title.line, p_title.number, p_due, p_amount);
END;
$$;

-- Os remetentes de fatura das programações da filial da caixa (para a rotina saber o que ler).
CREATE FUNCTION app.mail_expense_senders(p_account_id uuid) RETURNS text[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_mail_worker();
  RETURN COALESCE((
    SELECT pg_catalog.array_agg(DISTINCT s.sender_email)
      FROM public.branch_mail_account a
      JOIN public.expense_schedule s ON s.branch_id = a.branch_id AND s.deleted_at IS NULL AND s.sender_email IS NOT NULL
     WHERE a.id = p_account_id AND a.deleted_at IS NULL), ARRAY[]::text[]);
END;
$$;

-- A despesa de uma fatura que chegou (uso interno): entre as despesas ativas das programações com
-- aquele remetente, a de vencimento mais perto do vencimento lido (até 20 dias); sem vencimento
-- lido, a que vence de 10 dias antes a 45 dias depois da chegada, primeiro as sem baixa. Se couber
-- em mais de uma programação, ninguém escolhe: fica para vincular à mão.
CREATE FUNCTION app.expense_mail_target(p_branch_id uuid, p_sender text, p_due date, p_received date) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH candidate AS (
    SELECT e.id, e.schedule_id, k.due_date, k.paid
      FROM public.expense_schedule s
      JOIN public.expense e ON e.schedule_id = s.id AND e.deleted_at IS NULL AND e.status = 'active'
      JOIN LATERAL (
        SELECT pg_catalog.min(p.due_date) AS due_date, pg_catalog.sum(p.paid_principal) AS paid
          FROM public.purchase_payable p WHERE p.expense_id = e.id AND p.deleted_at IS NULL) k ON true
     WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL AND s.sender_email = p_sender
       AND CASE WHEN p_due IS NOT NULL THEN pg_catalog.abs(k.due_date - p_due) <= 20
                ELSE k.due_date BETWEEN p_received - 10 AND p_received + 45 END
  )
  SELECT c.id FROM candidate c
   WHERE (SELECT pg_catalog.count(DISTINCT x.schedule_id) FROM candidate x) = 1
   ORDER BY CASE WHEN p_due IS NULL AND c.paid > 0 THEN 1 ELSE 0 END,
            pg_catalog.abs(c.due_date - COALESCE(p_due, p_received)), c.due_date, c.id
   LIMIT 1;
$$;

-- Aplica uma fatura recebida a uma despesa (uso interno) e devolve o resultado.
CREATE FUNCTION app.apply_expense_mail(p_mail_id uuid, p_expense_id uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_mail public.expense_mail;
  v_expense public.expense;
  v_title public.purchase_payable;
  v_titles integer;
  v_due date;
  v_outcome text;
  v_taxes jsonb;
BEGIN
  SELECT * INTO v_mail FROM public.expense_mail m WHERE m.id = p_mail_id FOR UPDATE;
  SELECT * INTO v_expense FROM public.expense e WHERE e.id = p_expense_id FOR UPDATE;
  SELECT pg_catalog.count(*) INTO v_titles FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL;
  SELECT * INTO v_title FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL ORDER BY p.line LIMIT 1 FOR UPDATE;
  -- Vencimento fora do razoável não vale: fica o da despesa.
  v_due := CASE WHEN v_mail.due_date BETWEEN v_today - 60 AND v_today + 400 THEN v_mail.due_date ELSE v_title.due_date END;

  IF v_mail.amount IS NULL THEN
    v_outcome := 'unread';
  ELSIF v_expense.status = 'active' AND v_titles = 1 AND v_title.paid_principal = 0 THEN
    v_outcome := CASE WHEN v_mail.amount = v_expense.amount AND v_due = v_title.due_date THEN 'unchanged' ELSE 'updated' END;
    PERFORM app.apply_expense_amount(v_expense, v_title, v_mail.amount, v_due);
  ELSE
    v_outcome := CASE WHEN v_mail.amount = v_expense.amount THEN 'unchanged' ELSE 'diverged' END;
  END IF;

  UPDATE public.expense_mail
     SET expense_id = v_expense.id, outcome = v_outcome,
         previous_amount = CASE WHEN v_outcome = 'updated' THEN v_expense.amount END,
         previous_due_date = CASE WHEN v_outcome = 'updated' THEN v_title.due_date END
   WHERE id = v_mail.id;
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_expense.economic_group_id, v_expense.branch_id, v_expense.id, 'mail', app.current_user_id());

  -- Impostos do XML: entram quando a despesa não mudou de valor por fora da fatura (atualizada ou
  -- igual) e não está cancelada. O "gera crédito" já marcado em cada imposto continua.
  IF v_outcome IN ('updated', 'unchanged') AND v_expense.status = 'active' AND pg_catalog.jsonb_array_length(v_mail.taxes) > 0 THEN
    SELECT pg_catalog.jsonb_agg(t.value || pg_catalog.jsonb_build_object('creditable', COALESCE(x.creditable, false)))
      INTO v_taxes
      FROM pg_catalog.jsonb_array_elements(v_mail.taxes) t
      LEFT JOIN public.expense_tax x ON x.expense_id = v_expense.id AND x.deleted_at IS NULL AND x.kind = t.value ->> 'kind';
    SELECT * INTO v_expense FROM public.expense e WHERE e.id = p_expense_id;
    BEGIN
      PERFORM app.replace_expense_taxes(v_expense, v_taxes, 'xml');
    EXCEPTION WHEN SQLSTATE 'FA274' THEN
      -- Imposto que não fecha com a despesa fica só na fatura recebida.
      NULL;
    END;
  END IF;
  RETURN v_outcome;
END;
$$;

-- A rotina de e-mail registra a fatura de um remetente cadastrado e já a aplica à despesa.
-- p_invoice: {source: xml|boleto|utility|none, amount, dueDate, number, taxes[{kind, base, rate, amount}]}.
-- A mesma mensagem não entra duas vezes: devolve a que já existe, com duplicate.
CREATE FUNCTION app.mail_expense_invoice(
  p_account_id uuid, p_uid_validity text, p_uid bigint, p_received_at timestamptz, p_sender text, p_invoice jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_invoice, '{}'::jsonb);
  v_account public.branch_mail_account;
  v_sender text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_sender, '')));
  v_received timestamptz := COALESCE(p_received_at, pg_catalog.now());
  v_source text := COALESCE(d ->> 'source', 'none');
  v_amount numeric;
  v_due date;
  v_number text := NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(d ->> 'number', '')), 60), '');
  v_taxes jsonb := COALESCE(NULLIF(d -> 'taxes', 'null'::jsonb), '[]'::jsonb);
  v_id uuid;
  v_expense uuid;
  v_outcome text := 'unlinked';
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_account FROM public.branch_mail_account a WHERE a.id = p_account_id AND a.deleted_at IS NULL;
  IF NOT FOUND OR p_uid_validity IS NULL OR p_uid_validity !~ '^[0-9]{1,20}$' OR p_uid IS NULL OR p_uid < 0
     OR v_source NOT IN ('xml', 'boleto', 'utility', 'none') OR pg_catalog.jsonb_typeof(v_taxes) <> 'array'
     OR NOT EXISTS (SELECT 1 FROM public.expense_schedule s
                     WHERE s.branch_id = v_account.branch_id AND s.deleted_at IS NULL AND s.sender_email = v_sender) THEN
    RAISE EXCEPTION 'Os dados da fatura recebida por e-mail são inválidos.' USING ERRCODE = 'FA276', DETAIL = 'Caixa, mensagem, origem ou remetente.';
  END IF;
  SELECT m.id INTO v_id FROM public.expense_mail m
   WHERE m.mail_account_id = v_account.id AND m.uid_validity = p_uid_validity AND m.uid = p_uid AND m.deleted_at IS NULL;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('id', v_id, 'duplicate', true);
  END IF;
  BEGIN
    v_amount := pg_catalog.round((d ->> 'amount')::numeric, 2);
    v_due := (d ->> 'dueDate')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da fatura recebida por e-mail são inválidos.' USING ERRCODE = 'FA276', DETAIL = 'Valor ou vencimento lido.';
  END;
  -- Valor que não serve é como nada lido: a fatura fica guardada para conferir.
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount > 9999999999.99 OR v_source = 'none' THEN
    v_amount := NULL;
    v_due := NULL;
    v_source := 'none';
    v_taxes := '[]'::jsonb;
  END IF;

  INSERT INTO public.expense_mail (economic_group_id, branch_id, mail_account_id, uid_validity, uid, received_at, sender_email,
                                   read_source, amount, due_date, document_number, taxes)
  VALUES (v_account.economic_group_id, v_account.branch_id, v_account.id, p_uid_validity, p_uid, v_received, v_sender,
          v_source, v_amount, v_due, v_number, v_taxes)
  RETURNING id INTO v_id;
  v_expense := app.expense_mail_target(v_account.branch_id, v_sender, v_due, (v_received AT TIME ZONE 'America/Sao_Paulo')::date);
  IF v_expense IS NOT NULL THEN
    v_outcome := app.apply_expense_mail(v_id, v_expense);
  END IF;
  -- O que mudou sozinho ou conferiu não pede conferência de ninguém.
  UPDATE public.expense_mail SET resolved_at = pg_catalog.now() WHERE id = v_id AND v_outcome IN ('updated', 'unchanged');
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'duplicate', false, 'outcome', v_outcome, 'expense_id', v_expense);
END;
$$;

-- Guarda um anexo da fatura recebida (até 10 por mensagem, 10 MB cada).
CREATE FUNCTION app.mail_expense_file(
  p_mail_id uuid, p_name text, p_content_type text, p_kind text, p_content bytea, p_sha256 text, p_was_read boolean
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_mail public.expense_mail;
  v_id uuid;
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_mail FROM public.expense_mail m WHERE m.id = p_mail_id AND m.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND OR p_content IS NULL
     OR (SELECT pg_catalog.count(*) FROM public.expense_mail_file f WHERE f.expense_mail_id = p_mail_id AND f.deleted_at IS NULL) >= 10 THEN
    RAISE EXCEPTION 'Os dados da fatura recebida por e-mail são inválidos.' USING ERRCODE = 'FA276', DETAIL = 'Anexo sem fatura ou além do limite.';
  END IF;
  INSERT INTO public.expense_mail_file (economic_group_id, branch_id, expense_mail_id, file_name, kind, content_type, size, sha256, content, was_read)
  VALUES (v_mail.economic_group_id, v_mail.branch_id, v_mail.id,
          COALESCE(NULLIF(pg_catalog.left(pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_name, ''), '[[:cntrl:]/\\]', '', 'g')), 200), ''), 'anexo'),
          p_kind, COALESCE(NULLIF(pg_catalog.left(p_content_type, 100), ''), 'application/octet-stream'),
          pg_catalog.octet_length(p_content), p_sha256, p_content, COALESCE(p_was_read, false))
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Faturas recebidas por e-mail. p_filters: {status: pending|all, branch}. Pendente é a que pede
-- alguém: sem despesa, divergente ou sem nada lido, ainda não conferida. Vem com as despesas que
-- podem receber uma fatura sem despesa (ativas, dos últimos meses, nas filiais em que a pessoa lança).
CREATE FUNCTION app.expense_mails(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_view uuid[] := app.permitted_branch_ids('expenses.view');
  v_manage uuid[] := app.permitted_branch_ids('expenses.manage');
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'pending');
  f_branch uuid;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_view) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Faturas por e-mail: sem expenses.view.';
  END IF;
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das faturas por e-mail.';
  END;
  IF f_status NOT IN ('pending', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das faturas por e-mail.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'pending', (SELECT pg_catalog.count(*) FROM public.expense_mail m
                 WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL AND m.branch_id = ANY (v_view) AND m.resolved_at IS NULL),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(r.j ORDER BY r.received_at DESC, r.id DESC) FROM (
        SELECT m.id, m.received_at, pg_catalog.jsonb_build_object(
                 'id', m.id, 'branch_id', m.branch_id, 'branch_name', b.name, 'received_at', m.received_at, 'sender_email', m.sender_email,
                 'read_source', m.read_source, 'amount', m.amount, 'due_date', m.due_date, 'document_number', m.document_number,
                 'outcome', m.outcome, 'previous_amount', m.previous_amount, 'previous_due_date', m.previous_due_date,
                 'resolved', m.resolved_at IS NOT NULL, 'resolved_at', m.resolved_at, 'resolved_by_name', u.name,
                 'can_manage', m.branch_id = ANY (v_manage),
                 'expense', CASE WHEN e.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
                   'id', e.id, 'month', pg_catalog.to_char(e.competence, 'YYYY-MM'), 'amount', e.amount, 'type_name', t.name,
                   'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name)) END,
                 'files', app.expense_mail_files(m.id)) AS j
          FROM public.expense_mail m
          JOIN public.branch b ON b.id = m.branch_id
          LEFT JOIN public.user_account u ON u.id = m.resolved_by
          LEFT JOIN public.expense e ON e.id = m.expense_id
          LEFT JOIN public.expense_type t ON t.id = e.type_id
          LEFT JOIN public.supplier s ON s.id = e.supplier_id
         WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL AND m.branch_id = ANY (v_view)
           AND (f_branch IS NULL OR m.branch_id = f_branch)
           AND (f_status = 'all' OR m.resolved_at IS NULL)
         ORDER BY m.received_at DESC, m.id DESC LIMIT 200) r), '[]'::jsonb),
    'expenses', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', e.id, 'branch_id', e.branch_id, 'month', pg_catalog.to_char(e.competence, 'YYYY-MM'), 'amount', e.amount,
               'type_name', t.name, 'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name), 'description', e.description)
               ORDER BY e.competence DESC, pg_catalog.lower(t.name), e.id)
        FROM public.expense e
        JOIN public.expense_type t ON t.id = e.type_id
        JOIN public.supplier s ON s.id = e.supplier_id
       WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.status = 'active' AND e.branch_id = ANY (v_manage)
         AND e.competence >= (pg_catalog.date_trunc('month', v_today) - interval '3 months')::date), '[]'::jsonb));
END;
$$;

-- Os anexos de uma fatura recebida, sem o conteúdo (uso interno das consultas).
CREATE FUNCTION app.expense_mail_files(p_mail_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', f.id, 'name', f.file_name, 'kind', f.kind, 'size', f.size, 'was_read', f.was_read) ORDER BY f.created_at, f.id), '[]'::jsonb)
    FROM public.expense_mail_file f WHERE f.expense_mail_id = p_mail_id AND f.deleted_at IS NULL;
$$;

-- O conteúdo de um anexo, para quem vê as despesas da filial.
CREATE FUNCTION app.expense_mail_file(p_file_id uuid) RETURNS TABLE (file_name text, content_type text, kind text, content bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  RETURN QUERY
    SELECT f.file_name, f.content_type, f.kind, f.content FROM public.expense_mail_file f
     WHERE f.id = p_file_id AND f.deleted_at IS NULL AND f.economic_group_id = app.current_user_group()
       AND app.has_permission('expenses.view', f.branch_id);
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_mail_file %s.', p_file_id);
  END IF;
END;
$$;

-- A fatura pendente, travada e conferida, para quem lança despesas na filial (uso interno).
CREATE FUNCTION app.pending_expense_mail(p_mail_id uuid) RETURNS public.expense_mail
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_mail public.expense_mail;
BEGIN
  SELECT * INTO v_mail FROM public.expense_mail m
   WHERE m.id = p_mail_id AND m.economic_group_id = app.current_user_group() AND m.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_mail %s.', p_mail_id);
  END IF;
  IF NOT app.has_permission('expenses.manage', v_mail.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_mail.branch_id);
  END IF;
  IF v_mail.resolved_at IS NOT NULL THEN
    RAISE EXCEPTION 'Esta fatura recebida por e-mail já foi conferida.' USING ERRCODE = 'FA275', DETAIL = pg_catalog.format('expense_mail %s.', p_mail_id);
  END IF;
  RETURN v_mail;
END;
$$;

-- Vincula uma fatura sem despesa a uma despesa da mesma filial: vale a mesma regra da chegada.
CREATE FUNCTION app.link_expense_mail(p_mail_id uuid, p_expense_id uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_mail public.expense_mail := app.pending_expense_mail(p_mail_id);
  v_outcome text;
BEGIN
  IF v_mail.expense_id IS NOT NULL THEN
    RAISE EXCEPTION 'Esta fatura recebida por e-mail já foi conferida.' USING ERRCODE = 'FA275', DETAIL = pg_catalog.format('expense_mail %s com despesa.', p_mail_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.expense e
                  WHERE e.id = p_expense_id AND e.branch_id = v_mail.branch_id AND e.deleted_at IS NULL AND e.status = 'active') THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense %s.', p_expense_id);
  END IF;
  v_outcome := app.apply_expense_mail(v_mail.id, p_expense_id);
  UPDATE public.expense_mail SET resolved_at = pg_catalog.now(), resolved_by = app.current_user_id()
   WHERE id = v_mail.id AND v_outcome IN ('updated', 'unchanged');
  RETURN v_outcome;
END;
$$;

-- Marca o aviso como conferido (a fatura e os anexos continuam guardados).
CREATE FUNCTION app.resolve_expense_mail(p_mail_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_mail public.expense_mail := app.pending_expense_mail(p_mail_id);
BEGIN
  UPDATE public.expense_mail SET resolved_at = pg_catalog.now(), resolved_by = app.current_user_id() WHERE id = v_mail.id;
END;
$$;

CREATE OR REPLACE FUNCTION app.confirm_expense_amount(p_expense_id uuid, p_data jsonb)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_expense public.expense;
  v_title public.purchase_payable;
  v_titles integer;
  v_amount numeric;
  v_due date;
BEGIN
  SELECT * INTO v_expense FROM public.expense e
   WHERE e.id = p_expense_id AND e.economic_group_id = app.current_user_group() AND e.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense %s.', p_expense_id);
  END IF;
  IF NOT app.has_permission('expenses.manage', v_expense.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_expense.branch_id);
  END IF;
  SELECT pg_catalog.count(*) INTO v_titles FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL;
  SELECT * INTO v_title FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL ORDER BY p.line LIMIT 1 FOR UPDATE;
  IF v_expense.status <> 'active' OR (v_expense.schedule_id IS NULL AND NOT v_expense.amount_pending)
     OR v_titles <> 1 OR v_title.paid_principal > 0 THEN
    RAISE EXCEPTION 'Esta despesa não pode ter o valor ajustado.'
      USING ERRCODE = 'FA273', DETAIL = pg_catalog.format('expense %s em %s, %s título(s).', v_expense.id, v_expense.status, v_titles);
  END IF;
  BEGIN
    v_amount := (p_data ->> 'amount')::numeric;
    IF COALESCE(p_data ->> 'dueDate', '') <> '' AND (p_data ->> 'dueDate') !~ '^\d{4}-\d{2}-\d{2}$' THEN
      RAISE EXCEPTION 'vencimento';
    END IF;
    v_due := COALESCE(NULLIF(p_data ->> 'dueDate', '')::date, v_title.due_date);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor ou vencimento do ajuste.';
  END;
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_due NOT BETWEEN DATE '2000-01-01' AND v_today + 3660 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor ou vencimento do ajuste.';
  END IF;

  PERFORM app.apply_expense_amount(v_expense, v_title, v_amount, v_due);
  IF v_amount = v_expense.amount AND v_due = v_title.due_date THEN
    RETURN;
  END IF;
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_expense.economic_group_id, v_expense.branch_id, v_expense.id, 'adjusted', app.current_user_id());
END;
$function$;

CREATE OR REPLACE FUNCTION app.save_expense_schedule(p_id uuid, p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_current public.expense_schedule;
  v_branch uuid;
  v_type uuid;
  v_supplier uuid;
  v_day integer;
  v_amount numeric;
  v_kind text := d ->> 'amountKind';
  v_starts date;
  v_ends date;
  v_active boolean;
  v_description text := NULLIF(pg_catalog.btrim(d ->> 'description'), '');
  v_allocations jsonb := COALESCE(NULLIF(d -> 'allocations', 'null'::jsonb), '[]'::jsonb);
  v_sender text := NULLIF(pg_catalog.lower(pg_catalog.btrim(COALESCE(d ->> 'senderEmail', ''))), '');
  v_id uuid;
BEGIN
  BEGIN
    v_branch := (d ->> 'branch')::uuid;
    v_type := (d ->> 'type')::uuid;
    v_supplier := (d ->> 'supplier')::uuid;
    v_day := (d ->> 'dueDay')::integer;
    v_amount := (d ->> 'amount')::numeric;
    v_active := COALESCE((d ->> 'isActive')::boolean, true);
    IF COALESCE(d ->> 'startsOn', '') !~ '^\d{4}-(0[1-9]|1[0-2])$'
       OR (COALESCE(d ->> 'endsOn', '') <> '' AND (d ->> 'endsOn') !~ '^\d{4}-(0[1-9]|1[0-2])$') THEN
      RAISE EXCEPTION 'vigência';
    END IF;
    v_starts := ((d ->> 'startsOn') || '-01')::date;
    v_ends := (NULLIF(d ->> 'endsOn', '') || '-01')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da programação são inválidos.' USING ERRCODE = 'FA272', DETAIL = 'Filial, tipo, fornecedor, dia, valor ou vigência.';
  END;
  IF p_id IS NOT NULL THEN
    SELECT * INTO v_current FROM public.expense_schedule s
     WHERE s.id = p_id AND s.economic_group_id = v_group AND s.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_schedule %s.', p_id);
    END IF;
    IF NOT app.has_permission('expenses.configure', v_current.branch_id) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.'
        USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.configure na filial %s.', v_current.branch_id);
    END IF;
  END IF;
  IF v_branch IS NULL OR v_group IS NULL OR app.branch_group(v_branch) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.configure', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.configure na filial %s.', v_branch);
  END IF;
  IF v_day IS NULL OR v_day NOT BETWEEN 1 AND 31
     OR v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_kind IS NULL OR v_kind NOT IN ('fixed', 'variable')
     OR v_starts < DATE '2000-01-01' OR v_starts > DATE '2100-01-01' OR v_ends < v_starts OR v_ends > DATE '2100-01-01'
     OR pg_catalog.length(v_description) > 200
     OR pg_catalog.length(v_sender) > 254 OR v_sender !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$'
     OR v_type IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.expense_type t
           WHERE t.id = v_type AND t.economic_group_id = v_group AND t.deleted_at IS NULL
             AND (t.is_active OR t.id = v_current.type_id))
     OR v_supplier IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.supplier s WHERE s.id = v_supplier AND s.economic_group_id = v_group AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da programação são inválidos.' USING ERRCODE = 'FA272', DETAIL = 'Dia, valor, vigência, tipo, fornecedor ou remetente.';
  END IF;
  PERFORM app.check_expense_allocations(v_group, v_allocations);
  -- Guarda só o que interessa do rateio, com o percentual como número.
  v_allocations := COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch', a.value ->> 'branch', 'percent', (a.value ->> 'percent')::numeric) ORDER BY a.ordinality)
      FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS a(value, ordinality)), '[]'::jsonb);

  IF p_id IS NULL THEN
    INSERT INTO public.expense_schedule (economic_group_id, type_id, branch_id, supplier_id, description, due_day, amount, amount_kind,
                                         allocations, starts_on, ends_on, is_active, sender_email, created_by)
    VALUES (v_group, v_type, v_branch, v_supplier, v_description, v_day, v_amount, v_kind, v_allocations, v_starts, v_ends, v_active, v_sender, app.current_user_id())
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.expense_schedule
       SET type_id = v_type, branch_id = v_branch, supplier_id = v_supplier, description = v_description, due_day = v_day, amount = v_amount,
           amount_kind = v_kind, allocations = v_allocations, starts_on = v_starts, ends_on = v_ends, is_active = v_active, sender_email = v_sender
     WHERE id = p_id
    RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END;
$function$;

CREATE OR REPLACE FUNCTION app.expense_schedules()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('expenses.configure');
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Programações sem expenses.configure.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', s.id, 'type_id', s.type_id, 'type_name', t.name, 'branch_id', s.branch_id, 'branch_name', b.name,
             'supplier_id', s.supplier_id, 'supplier_name', COALESCE(NULLIF(p.trade_name, ''), p.legal_name),
             'description', s.description, 'due_day', s.due_day, 'amount', s.amount, 'amount_kind', s.amount_kind,
             'allocations', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'branch_id', a.value ->> 'branch', 'branch_name', ab.name, 'percent', (a.value ->> 'percent')::numeric) ORDER BY a.ordinality)
                 FROM pg_catalog.jsonb_array_elements(s.allocations) WITH ORDINALITY AS a(value, ordinality)
                 JOIN public.branch ab ON ab.id = (a.value ->> 'branch')::uuid), '[]'::jsonb),
             'starts_on', pg_catalog.to_char(s.starts_on, 'YYYY-MM'), 'ends_on', pg_catalog.to_char(s.ends_on, 'YYYY-MM'),
             'is_active', s.is_active, 'sender_email', s.sender_email,
             'last_competence', (SELECT pg_catalog.to_char(pg_catalog.max(e.competence), 'YYYY-MM')
                                   FROM public.expense e WHERE e.schedule_id = s.id AND e.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(t.name), b.name, s.created_at, s.id)
      FROM public.expense_schedule s
      JOIN public.expense_type t ON t.id = s.type_id
      JOIN public.branch b ON b.id = s.branch_id
      JOIN public.supplier p ON p.id = s.supplier_id
     WHERE s.economic_group_id = v_group AND s.deleted_at IS NULL AND s.branch_id = ANY (v_branches)), '[]'::jsonb);
END;
$function$;

CREATE OR REPLACE FUNCTION app.expenses(p_filters jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_view uuid[] := app.expense_view_branches();
  f_month date;
  f_branch uuid;
  f_type uuid;
  f_supplier uuid;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'active');
  v_rows jsonb;
  v_by_type jsonb;
  v_by_branch jsonb;
  v_total numeric;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_view) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Despesas: sem expenses.view.';
  END IF;
  BEGIN
    IF COALESCE(f ->> 'month', '') <> '' AND (f ->> 'month') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
      RAISE EXCEPTION 'mês';
    END IF;
    f_month := COALESCE((NULLIF(f ->> 'month', '') || '-01')::date, pg_catalog.date_trunc('month', v_today)::date);
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_type := NULLIF(f ->> 'type', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das despesas.';
  END;
  IF f_status NOT IN ('active', 'open', 'paid', 'cancelled', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das despesas.';
  END IF;

  WITH base AS (
    SELECT e.*, t.name AS type_name, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, b.name AS branch_name,
           u.name AS created_by_name, cu.name AS cancelled_by_name,
           CASE WHEN e.status = 'cancelled' THEN 'cancelled'
                WHEN k.paid = e.amount THEN 'paid'
                WHEN k.paid > 0 THEN 'partial'
                ELSE 'open' END AS situation,
           COALESCE(k.paid, 0) AS paid, k.next_due, COALESCE(k.overdue, false) AS overdue
      FROM public.expense e
      JOIN public.expense_type t ON t.id = e.type_id
      JOIN public.supplier s ON s.id = e.supplier_id
      JOIN public.branch b ON b.id = e.branch_id
      LEFT JOIN public.user_account u ON u.id = e.created_by
      LEFT JOIN public.user_account cu ON cu.id = e.cancelled_by
      LEFT JOIN LATERAL (
        SELECT pg_catalog.sum(p.paid_principal) AS paid,
               pg_catalog.min(p.due_date) FILTER (WHERE p.status <> 'paid') AS next_due,
               pg_catalog.bool_or(p.status <> 'paid' AND p.due_date < v_today) AS overdue
          FROM public.purchase_payable p WHERE p.expense_id = e.id AND p.deleted_at IS NULL) k ON true
     WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.competence = f_month
       AND (e.branch_id = ANY (v_view)
            OR EXISTS (SELECT 1 FROM public.expense_allocation a
                        WHERE a.expense_id = e.id AND a.deleted_at IS NULL AND a.branch_id = ANY (v_view)))
       AND (f_branch IS NULL OR e.branch_id = f_branch
            OR EXISTS (SELECT 1 FROM public.expense_allocation a
                        WHERE a.expense_id = e.id AND a.deleted_at IS NULL AND a.branch_id = f_branch))
       AND (f_type IS NULL OR e.type_id = f_type)
       AND (f_supplier IS NULL OR e.supplier_id = f_supplier)
  ), shown AS (
    SELECT * FROM base x
     WHERE CASE f_status WHEN 'active' THEN x.situation <> 'cancelled'
                         WHEN 'open' THEN x.situation IN ('open', 'partial')
                         WHEN 'paid' THEN x.situation = 'paid'
                         WHEN 'cancelled' THEN x.situation = 'cancelled'
                         ELSE true END
  ), cost AS (
    SELECT x.type_id, x.type_name, a.branch_id, a.amount
      FROM shown x
      JOIN public.expense_allocation a ON a.expense_id = x.id AND a.deleted_at IS NULL
     WHERE x.situation <> 'cancelled' AND a.branch_id = ANY (v_view) AND (f_branch IS NULL OR a.branch_id = f_branch)
  )
  SELECT
    COALESCE((SELECT pg_catalog.jsonb_agg(r.j ORDER BY r.first_due NULLS LAST, r.created_at, r.id) FROM (
      SELECT x.id, x.created_at,
             (SELECT pg_catalog.min(p.due_date) FROM public.purchase_payable p WHERE p.expense_id = x.id) AS first_due,
             pg_catalog.jsonb_build_object(
               'id', x.id, 'branch_id', x.branch_id, 'branch_name', x.branch_name, 'type_id', x.type_id, 'type_name', x.type_name,
               'supplier_id', x.supplier_id, 'supplier_name', x.supplier_name, 'description', x.description,
               'document_number', x.document_number, 'competence', x.competence, 'amount', x.amount, 'paid', x.paid,
               'balance', CASE WHEN x.situation = 'cancelled' THEN 0 ELSE x.amount - x.paid END,
               'status', x.situation, 'amount_pending', x.amount_pending AND x.situation <> 'cancelled', 'scheduled', x.schedule_id IS NOT NULL,
               'can_adjust', x.situation = 'open' AND (x.schedule_id IS NOT NULL OR x.amount_pending), 'next_due', x.next_due, 'overdue', x.overdue AND x.situation <> 'cancelled',
               'cancel_reason', x.cancel_reason, 'cancelled_at', x.cancelled_at, 'cancelled_by_name', x.cancelled_by_name,
               'created_at', x.created_at, 'created_by_name', x.created_by_name,
               'can_manage', app.has_permission('expenses.manage', x.branch_id),
               'titles', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', p.id, 'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount,
                          'paid', p.paid_principal, 'status', p.status, 'paid_at', p.paid_at,
                          'overdue', p.status <> 'paid' AND p.due_date < v_today AND p.deleted_at IS NULL) ORDER BY p.line, p.id)
                   FROM public.purchase_payable p
                  WHERE p.expense_id = x.id AND (p.deleted_at IS NULL OR x.situation = 'cancelled')), '[]'::jsonb),
               'mails', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', m.id, 'received_at', m.received_at, 'read_source', m.read_source, 'amount', m.amount, 'due_date', m.due_date,
                          'document_number', m.document_number, 'outcome', m.outcome, 'previous_amount', m.previous_amount,
                          'previous_due_date', m.previous_due_date, 'resolved', m.resolved_at IS NOT NULL,
                          'files', app.expense_mail_files(m.id)) ORDER BY m.received_at DESC, m.id DESC)
                   FROM public.expense_mail m WHERE m.expense_id = x.id AND m.deleted_at IS NULL), '[]'::jsonb),
               'taxes', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'kind', tx.kind, 'base', tx.base, 'rate', tx.rate, 'amount', tx.amount, 'creditable', tx.creditable,
                          'source', tx.source) ORDER BY tx.kind)
                   FROM public.expense_tax tx WHERE tx.expense_id = x.id AND tx.deleted_at IS NULL), '[]'::jsonb),
               'allocations', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'branch_id', a.branch_id, 'branch_name', ab.name, 'percent', a.percent, 'amount', a.amount) ORDER BY ab.name)
                   FROM public.expense_allocation a JOIN public.branch ab ON ab.id = a.branch_id
                  WHERE a.expense_id = x.id AND a.deleted_at IS NULL), '[]'::jsonb)) AS j
        FROM shown x
       ORDER BY x.created_at DESC, x.id DESC LIMIT 500) r), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('type_id', g.type_id, 'name', g.type_name, 'amount', g.amount)
                     ORDER BY g.amount DESC, g.type_name)
                FROM (SELECT c.type_id, c.type_name, pg_catalog.sum(c.amount) AS amount FROM cost c GROUP BY c.type_id, c.type_name) g), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch_id', g.branch_id, 'name', g.name, 'amount', g.amount)
                     ORDER BY g.name)
                FROM (SELECT c.branch_id, b.name, pg_catalog.sum(c.amount) AS amount
                        FROM cost c JOIN public.branch b ON b.id = c.branch_id GROUP BY c.branch_id, b.name) g), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.sum(c.amount) FROM cost c), 0)
  INTO v_rows, v_by_type, v_by_branch, v_total;

  RETURN pg_catalog.jsonb_build_object(
    'today', v_today, 'month', pg_catalog.to_char(f_month, 'YYYY-MM'),
    'rows', v_rows, 'by_type', v_by_type, 'by_branch', v_by_branch, 'total', v_total);
END;
$function$;

GRANT SELECT ON expense_mail, v_expense_mail, expense_mail_file, v_expense_mail_file TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.mail_expense_senders(uuid), app.mail_expense_invoice(uuid, text, bigint, timestamptz, text, jsonb),
  app.mail_expense_file(uuid, text, text, text, bytea, text, boolean), app.expense_mails(jsonb), app.expense_mail_file(uuid),
  app.link_expense_mail(uuid, uuid), app.resolve_expense_mail(uuid)
TO farmaerp_app;
