-- Up Migration

-- Carta de correção do fornecedor, parte 3: a CC-e que o fornecedor registrou (evento 110110) chega
-- pela distribuição de documentos da Sefaz (resumo resEvento ou o evento completo procEventoNFe).
-- Fica guardada pela chave da nota; a pendência da nota pedida ou a pedir fica "recebida, confira"
-- (o texto da carta é livre: quem confere se cobre tudo é a pessoa). O resumo não traz o texto; o
-- evento completo, quando chega, completa a carta.

CREATE TABLE supplier_correction (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  access_key text NOT NULL CONSTRAINT supplier_correction_access_key_check CHECK (access_key ~ '^[0-9]{6}[0-9A-Z]{12}[0-9]{26}$'),
  sequence smallint NOT NULL CONSTRAINT supplier_correction_sequence_check CHECK (sequence BETWEEN 1 AND 20),
  protocol text CONSTRAINT supplier_correction_protocol_check CHECK (protocol ~ '^[0-9]{15}$'),
  registered_at timestamptz,
  -- Texto da correção: só no evento completo.
  correction text CONSTRAINT supplier_correction_text_check CHECK (length(correction) BETWEEN 1 AND 1000),
  xml text NOT NULL CONSTRAINT supplier_correction_xml_check CHECK (length(xml) BETWEEN 50 AND 200000),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX supplier_correction_key ON supplier_correction (economic_group_id, access_key, sequence) WHERE deleted_at IS NULL;
CREATE INDEX supplier_correction_branch_id_idx ON supplier_correction (branch_id);
CALL app.apply_table_standard('public.supplier_correction');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON supplier_correction
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'access_key', 'sequence');
CREATE POLICY supplier_correction_select ON supplier_correction FOR SELECT TO farmaerp_app
  USING (branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('purchases.view', branch_id));
CREATE VIEW v_supplier_correction WITH (security_invoker = true) AS SELECT * FROM supplier_correction WHERE deleted_at IS NULL;
GRANT SELECT ON supplier_correction, v_supplier_correction TO farmaerp_app;

-- Carta que chegou da Sefaz (rotina da distribuição). Repetida: o evento completo completa o resumo
-- (texto e XML); o resumo não apaga o que o completo trouxe.
CREATE FUNCTION app.dfe_record_correction(p_branch_id uuid, p_data jsonb, p_xml text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid;
  v_key text := p_data ->> 'accessKey';
  v_full boolean := NULLIF(pg_catalog.btrim(p_data ->> 'text'), '') IS NOT NULL;
BEGIN
  PERFORM app.require_dfe_worker();
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = p_branch_id;
  INSERT INTO public.supplier_correction (economic_group_id, branch_id, access_key, sequence, protocol, registered_at, correction, xml)
  VALUES (v_group, p_branch_id, v_key, (p_data ->> 'sequence')::smallint, p_data ->> 'protocol', (p_data ->> 'registeredAt')::timestamptz,
          NULLIF(pg_catalog.btrim(p_data ->> 'text'), ''), p_xml)
  ON CONFLICT (economic_group_id, access_key, sequence) WHERE deleted_at IS NULL DO UPDATE
     SET correction = CASE WHEN v_full THEN EXCLUDED.correction ELSE public.supplier_correction.correction END,
         xml = CASE WHEN v_full THEN EXCLUDED.xml ELSE public.supplier_correction.xml END,
         protocol = COALESCE(public.supplier_correction.protocol, EXCLUDED.protocol),
         registered_at = COALESCE(public.supplier_correction.registered_at, EXCLUDED.registered_at);
  -- A pendência da nota a pedir ou pedida fica recebida (a pessoa confere).
  UPDATE public.purchase_correction c SET status = 'received', received_at = pg_catalog.now()
    FROM public.purchase_invoice i
   WHERE c.invoice_id = i.id AND i.economic_group_id = v_group AND i.access_key = v_key AND i.deleted_at IS NULL
     AND c.status IN ('open', 'requested') AND c.deleted_at IS NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.dfe_record_correction(uuid, jsonb, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dfe_record_correction(uuid, jsonb, text) TO farmaerp_app;

-- A tela da pendência mostra as cartas recebidas da nota.
CREATE OR REPLACE FUNCTION app.purchase_correction(p_invoice_id uuid) RETURNS jsonb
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
      'email', (SELECT pg_catalog.jsonb_build_object('to', e.to_address, 'status', e.status, 'attempts', e.attempts,
                                                     'last_error', e.last_error, 'sent_at', e.sent_at)
                  FROM public.purchase_correction_email e WHERE e.correction_id = v_row.id AND e.deleted_at IS NULL),
      'letters', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'sequence', sc.sequence, 'protocol', sc.protocol, 'registered_at', sc.registered_at, 'correction', sc.correction)
                 ORDER BY sc.sequence DESC)
          FROM public.supplier_correction sc
         WHERE sc.economic_group_id = v_row.economic_group_id AND sc.access_key = i.access_key AND sc.deleted_at IS NULL
      ), '[]'::jsonb),
      'lines', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'item_number', it.item_number, 'description', it.description, 'field', l.field,
                 'invoice_value', l.invoice_value, 'correct_value', l.correct_value) ORDER BY it.item_number, l.field)
          FROM public.purchase_correction_line l JOIN public.purchase_invoice_item it ON it.id = l.invoice_item_id
         WHERE l.correction_id = v_row.id AND l.deleted_at IS NULL
      ), '[]'::jsonb))
      FROM public.supplier s
      JOIN public.purchase_invoice i ON i.id = v_row.invoice_id
      LEFT JOIN public.user_account ru ON ru.id = v_row.requested_by
      LEFT JOIN public.user_account du ON du.id = v_row.dismissed_by
     WHERE s.id = v_row.supplier_id
  );
END;
$$;
