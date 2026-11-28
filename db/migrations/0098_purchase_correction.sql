-- Up Migration

-- Carta de correção do fornecedor nas notas de entrada (só o emitente pode emitir a CC-e). Ao lançar
-- a nota, o que a loja corrigiu na conferência vira uma pendência: lote ou validade diferentes do XML
-- (inclusive o XML sem lote) e o registro no Ministério da Saúde (MS) da nota diferente do Catálogo.
-- A retaguarda monta o pedido ao fornecedor (texto pronto; o envio automático por e-mail vem no
-- próximo passo, para quem tiver a opção no cadastro), marca como pedida ou dispensa, e avisa quando
-- passa do prazo da rede sem a carta. Pendente de confirmação com a contabilidade (docs/base.md).

-- Fornecedor: pedir a carta automaticamente por e-mail.
ALTER TABLE supplier ADD COLUMN correction_by_email boolean NOT NULL DEFAULT false;
CREATE OR REPLACE VIEW v_supplier WITH (security_invoker = true) AS
  SELECT * FROM supplier WHERE deleted_at IS NULL;

CREATE OR REPLACE FUNCTION app.update_supplier(p_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_purchases_manage();
BEGIN
  UPDATE public.supplier s
     SET legal_name = COALESCE(app.clean_text(p_data ->> 'legalName'), ''),
         trade_name = app.clean_text(p_data ->> 'tradeName'),
         state_registration = app.clean_state_registration(p_data ->> 'stateRegistration'),
         phone = app.clean_digits(p_data ->> 'phone'),
         email = pg_catalog.lower(app.clean_text(p_data ->> 'email')),
         postal_code = app.clean_digits(p_data ->> 'postalCode'),
         street = app.clean_text(p_data ->> 'street'),
         street_number = app.clean_text(p_data ->> 'streetNumber'),
         complement = app.clean_text(p_data ->> 'complement'),
         district = app.clean_text(p_data ->> 'district'),
         city = app.clean_text(p_data ->> 'city'),
         city_code = app.clean_digits(p_data ->> 'cityCode'),
         state = pg_catalog.upper(app.clean_text(p_data ->> 'state')),
         -- Sem o campo, fica como está (telas antigas e importações não mexem nele).
         correction_by_email = COALESCE((p_data ->> 'correctionByEmail')::boolean, s.correction_by_email)
   WHERE s.id = p_id AND s.economic_group_id = group_id AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('supplier %s.', p_id);
  END IF;
END;
$$;

-- Prazo da rede para cobrar a carta (dias depois do pedido).
CREATE TABLE purchase_correction_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  reminder_days smallint NOT NULL DEFAULT 7 CONSTRAINT purchase_correction_setting_days_check CHECK (reminder_days BETWEEN 1 AND 90),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_correction_setting_group_key ON purchase_correction_setting (economic_group_id) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.purchase_correction_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_correction_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY purchase_correction_setting_select ON purchase_correction_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_purchase_correction_setting WITH (security_invoker = true) AS
  SELECT * FROM purchase_correction_setting WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_correction_setting, v_purchase_correction_setting TO farmaerp_app;

-- Prazo da rede (7 dias quando nunca foi configurado).
CREATE FUNCTION app.purchase_correction_days(p_group_id uuid) RETURNS integer
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE((SELECT s.reminder_days FROM public.purchase_correction_setting s
                    WHERE s.economic_group_id = p_group_id AND s.deleted_at IS NULL), 7)
$$;

-- Pendência da nota: uma por nota.
CREATE TABLE purchase_correction (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  supplier_id uuid NOT NULL REFERENCES supplier (id),
  -- open: a pedir; requested: pedida; received: chegou carta (conferir); dismissed: dispensada.
  status text NOT NULL DEFAULT 'open'
    CONSTRAINT purchase_correction_status_check CHECK (status IN ('open', 'requested', 'received', 'dismissed')),
  requested_at timestamptz,
  requested_by uuid REFERENCES user_account (id),
  request_channel text CONSTRAINT purchase_correction_channel_check CHECK (request_channel IN ('manual', 'email')),
  dismissed_at timestamptz,
  dismissed_by uuid REFERENCES user_account (id),
  dismiss_reason text CONSTRAINT purchase_correction_dismiss_reason_check CHECK (length(btrim(dismiss_reason)) BETWEEN 5 AND 255),
  received_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_correction_requested_check CHECK ((requested_at IS NULL) = (request_channel IS NULL)),
  CONSTRAINT purchase_correction_dismissed_check CHECK ((status = 'dismissed') = (dismissed_at IS NOT NULL AND dismiss_reason IS NOT NULL))
);
CREATE UNIQUE INDEX purchase_correction_invoice_key ON purchase_correction (invoice_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_correction_economic_group_id_idx ON purchase_correction (economic_group_id);
CREATE INDEX purchase_correction_branch_id_idx ON purchase_correction (branch_id, status);
CREATE INDEX purchase_correction_supplier_id_idx ON purchase_correction (supplier_id);
CREATE INDEX purchase_correction_requested_by_idx ON purchase_correction (requested_by);
CREATE INDEX purchase_correction_dismissed_by_idx ON purchase_correction (dismissed_by);
CALL app.apply_table_standard('public.purchase_correction');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_correction
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'invoice_id', 'supplier_id');
CREATE POLICY purchase_correction_select ON purchase_correction FOR SELECT TO farmaerp_app
  USING (branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('purchases.view', branch_id));
CREATE VIEW v_purchase_correction WITH (security_invoker = true) AS SELECT * FROM purchase_correction WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_correction, v_purchase_correction TO farmaerp_app;

-- O que corrigir: o item, o campo e o valor da nota contra o certo.
CREATE TABLE purchase_correction_line (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  correction_id uuid NOT NULL REFERENCES purchase_correction (id),
  invoice_item_id uuid NOT NULL REFERENCES purchase_invoice_item (id),
  field text NOT NULL CONSTRAINT purchase_correction_line_field_check CHECK (field IN ('batch', 'ms')),
  invoice_value text NOT NULL CONSTRAINT purchase_correction_line_invoice_value_check CHECK (length(invoice_value) BETWEEN 1 AND 500),
  correct_value text NOT NULL CONSTRAINT purchase_correction_line_correct_value_check CHECK (length(correct_value) BETWEEN 1 AND 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_correction_line_key ON purchase_correction_line (correction_id, invoice_item_id, field) WHERE deleted_at IS NULL;
CREATE INDEX purchase_correction_line_economic_group_id_idx ON purchase_correction_line (economic_group_id);
CREATE INDEX purchase_correction_line_item_idx ON purchase_correction_line (invoice_item_id);
CALL app.apply_table_standard('public.purchase_correction_line');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_correction_line
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'correction_id', 'invoice_item_id', 'field', 'invoice_value', 'correct_value');
CREATE POLICY purchase_correction_line_select ON purchase_correction_line FOR SELECT TO farmaerp_app
  USING (EXISTS (SELECT 1 FROM purchase_correction c WHERE c.id = purchase_correction_line.correction_id));
CREATE VIEW v_purchase_correction_line WITH (security_invoker = true) AS SELECT * FROM purchase_correction_line WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_correction_line, v_purchase_correction_line TO farmaerp_app;

-- A situação anda só para a frente: a pedir → pedida → recebida; a pedir ou pedida → dispensada.
CREATE FUNCTION app.guard_purchase_correction() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NEW.status IS DISTINCT FROM OLD.status AND NOT (
       (OLD.status = 'open' AND NEW.status IN ('requested', 'received', 'dismissed'))
    OR (OLD.status = 'requested' AND NEW.status IN ('received', 'dismissed'))
  ) THEN
    RAISE EXCEPTION 'Esta pendência de carta de correção não está numa situação que permita a operação.'
      USING ERRCODE = 'FA818', DETAIL = pg_catalog.format('purchase_correction %s de %s para %s.', OLD.id, OLD.status, NEW.status);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_purchase_correction BEFORE UPDATE ON purchase_correction
  FOR EACH ROW EXECUTE FUNCTION app.guard_purchase_correction();

-- Data no formato da tela.
CREATE FUNCTION app.br_date(p_date date) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT pg_catalog.to_char(p_date, 'DD/MM/YYYY') $$;

-- Lotes de um item como texto: "lote X, validade dd/mm/aaaa (quantidade)", em ordem.
CREATE FUNCTION app.purchase_batches_text(p_item_id uuid, p_source text) RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.string_agg(
           pg_catalog.format('lote %s, validade %s (%s)', b.batch_number, app.br_date(b.expires_on),
                             pg_catalog.rtrim(pg_catalog.rtrim(b.quantity::text, '0'), '.')),
           '; ' ORDER BY b.batch_number, b.expires_on)
    FROM public.purchase_invoice_item_batch b
   WHERE b.item_id = p_item_id AND b.source = p_source
     -- Os do XML ficam guardados (apagados logicamente) quando a loja digita os certos.
     AND (p_source = 'xml' OR b.deleted_at IS NULL)
$$;

-- Nota lançada: compara o que entrou com o que veio do fornecedor e cria a pendência.
CREATE FUNCTION app.purchase_correction_on_post() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
  v_item record;
  v_typed text;
  v_xml text;
BEGIN
  FOR v_item IN
    SELECT it.id, it.anvisa_code, cp.ms_registration
      FROM public.purchase_invoice_item it
      LEFT JOIN public.product p ON p.id = it.product_id
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
     WHERE it.invoice_id = NEW.id AND it.deleted_at IS NULL
     ORDER BY it.item_number, it.id
  LOOP
    -- Lote: a loja digitou lotes diferentes dos do XML (ou o XML veio sem lote).
    v_typed := app.purchase_batches_text(v_item.id, 'manual');
    v_xml := app.purchase_batches_text(v_item.id, 'xml');
    IF v_typed IS NOT NULL AND v_typed IS DISTINCT FROM v_xml THEN
      IF v_id IS NULL THEN
        INSERT INTO public.purchase_correction (economic_group_id, branch_id, invoice_id, supplier_id)
        VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, NEW.supplier_id)
        ON CONFLICT (invoice_id) WHERE deleted_at IS NULL DO NOTHING
        RETURNING id INTO v_id;
        EXIT WHEN v_id IS NULL;
      END IF;
      INSERT INTO public.purchase_correction_line (economic_group_id, correction_id, invoice_item_id, field, invoice_value, correct_value)
      VALUES (NEW.economic_group_id, v_id, v_item.id, 'batch', COALESCE(v_xml, 'sem lote'), v_typed);
    END IF;
    -- MS: o da nota difere do registro do Catálogo.
    IF v_item.anvisa_code ~ '^[0-9]{13}$' AND v_item.ms_registration IS NOT NULL AND v_item.ms_registration <> v_item.anvisa_code THEN
      IF v_id IS NULL THEN
        INSERT INTO public.purchase_correction (economic_group_id, branch_id, invoice_id, supplier_id)
        VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, NEW.supplier_id)
        ON CONFLICT (invoice_id) WHERE deleted_at IS NULL DO NOTHING
        RETURNING id INTO v_id;
        EXIT WHEN v_id IS NULL;
      END IF;
      INSERT INTO public.purchase_correction_line (economic_group_id, correction_id, invoice_item_id, field, invoice_value, correct_value)
      VALUES (NEW.economic_group_id, v_id, v_item.id, 'ms', v_item.anvisa_code, v_item.ms_registration);
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_correction_on_post AFTER UPDATE OF status ON purchase_invoice
  FOR EACH ROW WHEN (NEW.status = 'posted' AND OLD.status IS DISTINCT FROM 'posted')
  EXECUTE FUNCTION app.purchase_correction_on_post();

-- Texto do pedido ao fornecedor (para copiar, imprimir e o e-mail).
CREATE FUNCTION app.purchase_correction_text(p_correction_id uuid) RETURNS text
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_lines text;
BEGIN
  SELECT c.id, i.number, i.series, i.access_key, i.issued_at, b.name AS branch_name, b.cnpj AS branch_cnpj, co.legal_name AS company_name,
         s.legal_name AS supplier_name
    INTO v_row
    FROM public.purchase_correction c
    JOIN public.purchase_invoice i ON i.id = c.invoice_id
    JOIN public.branch b ON b.id = c.branch_id
    JOIN public.company co ON co.id = b.company_id
    JOIN public.supplier s ON s.id = c.supplier_id
   WHERE c.id = p_correction_id;
  SELECT pg_catalog.string_agg(
           pg_catalog.format('- Item %s (%s): %s informado na nota "%s"; o correto é "%s".',
             it.item_number, it.description,
             CASE l.field WHEN 'batch' THEN 'lote e validade' ELSE 'registro no Ministério da Saúde' END,
             l.invoice_value, l.correct_value),
           E'\n' ORDER BY it.item_number, l.field)
    INTO v_lines
    FROM public.purchase_correction_line l JOIN public.purchase_invoice_item it ON it.id = l.invoice_item_id
   WHERE l.correction_id = p_correction_id AND l.deleted_at IS NULL;
  RETURN pg_catalog.format(
    E'Prezados, %s:\n\nSolicitamos a emissão de carta de correção eletrônica (CC-e) para a NF-e nº %s, série %s, emitida em %s, chave de acesso %s, destinada a %s (CNPJ %s).\n\nCorreções:\n%s\n\nPor favor, enviem a carta de correção assim que registrada na Sefaz.\n\nAtenciosamente,\n%s',
    v_row.supplier_name, v_row.number, v_row.series, app.br_date((v_row.issued_at AT TIME ZONE 'America/Sao_Paulo')::date), v_row.access_key,
    v_row.company_name, v_row.branch_cnpj, COALESCE(v_lines, '-'), v_row.branch_name);
END;
$$;
REVOKE ALL ON FUNCTION app.purchase_correction_text(uuid) FROM PUBLIC;

-- A pendência da nota (FA006 se não existe ou quem pede não vê a nota). Para mudar, pede a permissão.
CREATE FUNCTION app.purchase_correction_of(p_invoice_id uuid, p_permission text) RETURNS public.purchase_correction
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction;
BEGIN
  SELECT * INTO v_row FROM public.purchase_correction c
   WHERE c.invoice_id = p_invoice_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF v_row.id IS NULL OR NOT app.has_permission('purchases.view', v_row.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_correction da nota %s.', p_invoice_id);
  END IF;
  IF p_permission IS NOT NULL AND NOT app.has_permission(p_permission, v_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('%s na filial %s.', p_permission, v_row.branch_id);
  END IF;
  RETURN v_row;
END;
$$;
REVOKE ALL ON FUNCTION app.purchase_correction_of(uuid, text) FROM PUBLIC;

-- Atraso: pedida há mais dias que o prazo da rede, sem a carta.
CREATE FUNCTION app.purchase_correction_overdue(p_row public.purchase_correction) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT p_row.status = 'requested'
     AND p_row.requested_at < pg_catalog.now() - pg_catalog.make_interval(days => app.purchase_correction_days(p_row.economic_group_id))
$$;

-- A pendência da nota para a tela (null quando a nota não tem pendência).
CREATE FUNCTION app.purchase_correction(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction;
BEGIN
  SELECT * INTO v_row FROM public.purchase_correction c
   WHERE c.invoice_id = p_invoice_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF v_row.id IS NULL THEN
    RETURN NULL;
  END IF;
  v_row := app.purchase_correction_of(p_invoice_id, NULL);
  RETURN (
    SELECT pg_catalog.jsonb_build_object(
      'id', v_row.id, 'status', v_row.status, 'requested_at', v_row.requested_at, 'request_channel', v_row.request_channel,
      'requested_by', ru.name, 'dismissed_at', v_row.dismissed_at, 'dismiss_reason', v_row.dismiss_reason, 'dismissed_by', du.name,
      'received_at', v_row.received_at, 'overdue', app.purchase_correction_overdue(v_row),
      'reminder_days', app.purchase_correction_days(v_row.economic_group_id),
      'due_at', CASE WHEN v_row.requested_at IS NOT NULL
                     THEN v_row.requested_at + pg_catalog.make_interval(days => app.purchase_correction_days(v_row.economic_group_id)) END,
      'supplier_email', s.email, 'correction_by_email', s.correction_by_email,
      'can_manage', app.has_permission('purchases.manage', v_row.branch_id),
      'text', app.purchase_correction_text(v_row.id),
      'lines', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'item_number', it.item_number, 'description', it.description, 'field', l.field,
                 'invoice_value', l.invoice_value, 'correct_value', l.correct_value) ORDER BY it.item_number, l.field)
          FROM public.purchase_correction_line l JOIN public.purchase_invoice_item it ON it.id = l.invoice_item_id
         WHERE l.correction_id = v_row.id AND l.deleted_at IS NULL
      ), '[]'::jsonb))
      FROM public.supplier s
      LEFT JOIN public.user_account ru ON ru.id = v_row.requested_by
      LEFT JOIN public.user_account du ON du.id = v_row.dismissed_by
     WHERE s.id = v_row.supplier_id
  );
END;
$$;

-- Marcada como pedida (o comprador mandou pelo canal de sempre).
CREATE FUNCTION app.request_purchase_correction(p_invoice_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction := app.purchase_correction_of(p_invoice_id, 'purchases.manage');
BEGIN
  IF v_row.status <> 'open' THEN
    RAISE EXCEPTION 'Esta pendência de carta de correção não está numa situação que permita a operação.'
      USING ERRCODE = 'FA818', DETAIL = v_row.status;
  END IF;
  UPDATE public.purchase_correction c
     SET status = 'requested', requested_at = pg_catalog.now(), requested_by = app.current_user_id(), request_channel = 'manual'
   WHERE c.id = v_row.id;
END;
$$;

-- Dispensada (a contabilidade disse que não precisa, ou foi resolvida de outro jeito), com o motivo.
CREATE FUNCTION app.dismiss_purchase_correction(p_invoice_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_correction := app.purchase_correction_of(p_invoice_id, 'purchases.manage');
BEGIN
  IF v_row.status NOT IN ('open', 'requested') THEN
    RAISE EXCEPTION 'Esta pendência de carta de correção não está numa situação que permita a operação.'
      USING ERRCODE = 'FA818', DETAIL = v_row.status;
  END IF;
  UPDATE public.purchase_correction c
     SET status = 'dismissed', dismissed_at = pg_catalog.now(), dismissed_by = app.current_user_id(), dismiss_reason = pg_catalog.btrim(p_reason)
   WHERE c.id = v_row.id;
END;
$$;

-- Pendências das filiais que a pessoa vê: as abertas e pedidas (e, com p_all, todas), as atrasadas primeiro.
CREATE FUNCTION app.purchase_corrections(p_all boolean) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(x.doc ORDER BY x.overdue DESC, x.created_at), '[]'::jsonb)
    FROM (
      SELECT c.created_at, app.purchase_correction_overdue(c) AS overdue, pg_catalog.jsonb_build_object(
               'id', c.id, 'invoice_id', c.invoice_id, 'number', i.number, 'series', i.series, 'supplier_name', s.legal_name,
               'branch_name', b.name, 'status', c.status, 'requested_at', c.requested_at, 'request_channel', c.request_channel,
               'overdue', app.purchase_correction_overdue(c), 'created_at', c.created_at,
               'lines', (SELECT pg_catalog.count(*) FROM public.purchase_correction_line l WHERE l.correction_id = c.id AND l.deleted_at IS NULL)) AS doc
        FROM public.purchase_correction c
        JOIN public.purchase_invoice i ON i.id = c.invoice_id
        JOIN public.supplier s ON s.id = c.supplier_id
        JOIN public.branch b ON b.id = c.branch_id
       WHERE c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
         AND c.branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('purchases.view', c.branch_id)
         AND (p_all OR c.status IN ('open', 'requested'))
    ) x
$$;

-- Prazo da rede: ler (quem vê compras) e mudar (quem gerencia compras em todas as filiais).
CREATE FUNCTION app.purchase_correction_setting() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('reminder_days', app.purchase_correction_days(app.current_user_group()),
                                       'can_edit', app.permission_group('purchases.manage') IS NOT NULL)
$$;

CREATE FUNCTION app.set_purchase_correction_days(p_days integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.permission_group('purchases.manage');
BEGIN
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'purchases.manage em todas as filiais.';
  END IF;
  INSERT INTO public.purchase_correction_setting (economic_group_id, reminder_days) VALUES (v_group, p_days)
  ON CONFLICT (economic_group_id) WHERE deleted_at IS NULL DO UPDATE SET reminder_days = EXCLUDED.reminder_days;
END;
$$;

REVOKE ALL ON FUNCTION
  app.purchase_correction(uuid), app.request_purchase_correction(uuid), app.dismiss_purchase_correction(uuid, text),
  app.purchase_corrections(boolean), app.purchase_correction_setting(), app.set_purchase_correction_days(integer)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.purchase_correction(uuid), app.request_purchase_correction(uuid), app.dismiss_purchase_correction(uuid, text),
  app.purchase_corrections(boolean), app.purchase_correction_setting(), app.set_purchase_correction_days(integer)
TO farmaerp_app;
