-- Confirmação da Operação (manifestação do destinatário, evento 210200) depois da conferência.
--   A ciência (210210) continua só liberando o XML. A confirmação declara à Sefaz, em nome da empresa,
--   que a mercadoria chegou e a operação aconteceu. Por isso:
--     * só vale para nota de compra com a conferência concluída (bateu ou divergência aceita), que não
--       foi cancelada pelo fornecedor nem descartada, dentro de 180 dias da autorização;
--     * a filial decide se a rotina confirma sozinha ao concluir a conferência (desligado por padrão);
--       com a opção desligada, quem pode gerenciar as notas confirma pelo botão na nota;
--     * ligar a opção não confirma as notas já conferidas: essas ficam para o botão.

ALTER TABLE branch_dfe_sync ADD COLUMN auto_confirmation boolean NOT NULL DEFAULT false;

CREATE TABLE purchase_operation_confirmation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  -- queued: aguardando envio; confirmed: registrada na Sefaz; refused: a Sefaz recusou.
  status text NOT NULL DEFAULT 'queued'
    CONSTRAINT purchase_operation_confirmation_status_check CHECK (status IN ('queued', 'confirmed', 'refused')),
  -- Pedida pela rotina (sem pessoa) ou por alguém na tela.
  auto boolean NOT NULL DEFAULT false,
  requested_by uuid REFERENCES user_account (id),
  requested_at timestamptz NOT NULL DEFAULT now(),
  attempts smallint NOT NULL DEFAULT 0
    CONSTRAINT purchase_operation_confirmation_attempts_check CHECK (attempts >= 0),
  attempt_at timestamptz,
  message text CONSTRAINT purchase_operation_confirmation_message_check CHECK (length(message) <= 500),
  protocol text CONSTRAINT purchase_operation_confirmation_protocol_check CHECK (protocol ~ '^[0-9]{15}$'),
  confirmed_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_operation_confirmation_requester_check CHECK ((requested_by IS NULL) = auto),
  CONSTRAINT purchase_operation_confirmation_confirmed_check CHECK ((status = 'confirmed') = (confirmed_at IS NOT NULL))
);
CREATE UNIQUE INDEX purchase_operation_confirmation_invoice_key ON purchase_operation_confirmation (invoice_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_operation_confirmation_queue_idx ON purchase_operation_confirmation (attempt_at)
  WHERE status = 'queued' AND deleted_at IS NULL;
CREATE INDEX purchase_operation_confirmation_economic_group_id_idx ON purchase_operation_confirmation (economic_group_id);
CREATE INDEX purchase_operation_confirmation_branch_id_idx ON purchase_operation_confirmation (branch_id);
CREATE INDEX purchase_operation_confirmation_requested_by_idx ON purchase_operation_confirmation (requested_by);
CALL app.apply_table_standard('public.purchase_operation_confirmation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_operation_confirmation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'invoice_id');
CREATE POLICY purchase_operation_confirmation_select ON purchase_operation_confirmation FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[])));
CREATE VIEW v_purchase_operation_confirmation WITH (security_invoker = true) AS
  SELECT * FROM purchase_operation_confirmation WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_operation_confirmation, v_purchase_operation_confirmation TO farmaerp_app;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned', 'arrived',
  'checkin_counted', 'checkin_accepted', 'payable_confirmed', 'prices_updated', 'operation_confirmed'
));

-- Por que a nota não pode ter a operação confirmada agora; vazio quando pode.
--   cancelled: cancelada pelo fornecedor ou descartada; operation: não é nota de compra (saída do
--   emitente); checkin: conferência não concluída; deadline: passou dos 180 dias da autorização.
CREATE FUNCTION app.operation_confirmation_blocker(p_invoice public.purchase_invoice) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_invoice.cancelled_at IS NOT NULL OR p_invoice.status IN ('cancelled', 'not_postable') THEN 'cancelled'
    WHEN p_invoice.operation_type IS DISTINCT FROM 1 THEN 'operation'
    WHEN NOT EXISTS (SELECT 1 FROM public.purchase_checkin k
                      WHERE k.invoice_id = p_invoice.id AND k.deleted_at IS NULL AND k.status IN ('done', 'accepted')) THEN 'checkin'
    WHEN COALESCE(p_invoice.authorized_at, p_invoice.issued_at) < pg_catalog.now() - interval '180 days' THEN 'deadline'
  END
$$;

-- Conferência concluída: com a opção da filial ligada, a nota entra na fila da confirmação.
CREATE FUNCTION app.queue_operation_confirmation() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
BEGIN
  IF NEW.status NOT IN ('done', 'accepted') OR NEW.deleted_at IS NOT NULL
     OR (TG_OP = 'UPDATE' AND OLD.status IN ('done', 'accepted')) THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.branch_dfe_sync y
                  WHERE y.branch_id = NEW.branch_id AND y.deleted_at IS NULL AND y.auto_confirmation) THEN
    RETURN NULL;
  END IF;
  SELECT * INTO v_invoice FROM public.purchase_invoice i WHERE i.id = NEW.invoice_id AND i.deleted_at IS NULL;
  IF NOT FOUND OR app.operation_confirmation_blocker(v_invoice) IS NOT NULL THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.purchase_operation_confirmation (economic_group_id, branch_id, invoice_id, auto)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, true)
  ON CONFLICT (invoice_id) WHERE deleted_at IS NULL DO NOTHING;
  RETURN NULL;
END;
$$;
CREATE TRIGGER queue_operation_confirmation AFTER INSERT OR UPDATE OF status ON purchase_checkin
  FOR EACH ROW EXECUTE FUNCTION app.queue_operation_confirmation();

-- Liga ou desliga a confirmação automática da filial. Quem cuida do certificado decide.
CREATE FUNCTION app.set_dfe_auto_confirmation(p_branch_id uuid, p_enabled boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('fiscal.certificate', p_branch_id);
BEGIN
  INSERT INTO public.branch_dfe_sync (economic_group_id, branch_id, enabled, auto_confirmation)
  SELECT c.economic_group_id, target.id, false, COALESCE(p_enabled, false)
    FROM public.company c WHERE c.id = target.company_id
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL
  DO UPDATE SET auto_confirmation = EXCLUDED.auto_confirmation;
END;
$$;

-- Registra o resultado na linha da confirmação e, quando registrada, na auditoria da nota.
CREATE FUNCTION app.finish_operation_confirmation(
  p_id uuid, p_registered boolean, p_protocol text, p_message text, p_final boolean
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row public.purchase_operation_confirmation;
BEGIN
  SELECT * INTO v_row FROM public.purchase_operation_confirmation c
   WHERE c.id = p_id AND c.deleted_at IS NULL AND c.status <> 'confirmed' FOR UPDATE;
  IF NOT FOUND THEN RETURN; END IF;
  IF COALESCE(p_registered, false) THEN
    UPDATE public.purchase_operation_confirmation c
       SET status = 'confirmed', confirmed_at = pg_catalog.clock_timestamp(), message = NULL,
           protocol = CASE WHEN p_protocol ~ '^[0-9]{15}$' THEN p_protocol END
     WHERE c.id = v_row.id;
    INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
    VALUES (v_row.economic_group_id, v_row.branch_id, v_row.invoice_id, 'operation_confirmed',
            pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('auto', NULLIF(v_row.auto, false))), v_row.requested_by);
  ELSE
    -- Recusa da Sefaz: na tela encerra na hora; na rotina, depois de 3 tentativas.
    UPDATE public.purchase_operation_confirmation c
       SET attempts = c.attempts + 1,
           message = pg_catalog.left(NULLIF(pg_catalog.btrim(COALESCE(p_message, '')), ''), 500),
           status = CASE WHEN p_final OR c.attempts + 1 >= 3 THEN 'refused' ELSE 'queued' END
     WHERE c.id = v_row.id;
  END IF;
END;
$$;

-- Confirmações que a rotina pode enviar agora: na fila, com certificado válido, nota do ambiente da
-- Sefaz em uso e ainda confirmável. Falha de rede não conta tentativa: tenta de novo em uma hora.
CREATE FUNCTION app.dfe_claim_confirmations(p_environment smallint, p_limit integer DEFAULT 10)
RETURNS TABLE (
  confirmation_id uuid, branch_id uuid, company_id uuid, cnpj text, access_key text,
  encrypted_pfx bytea, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  RETURN QUERY
  WITH due AS (
    SELECT c.id
      FROM public.purchase_operation_confirmation c
      JOIN public.purchase_invoice i ON i.id = c.invoice_id AND i.deleted_at IS NULL AND i.environment = p_environment
      JOIN public.branch_certificate bc ON bc.branch_id = c.branch_id AND bc.deleted_at IS NULL
           AND bc.valid_to > pg_catalog.now()
     WHERE c.deleted_at IS NULL AND c.status = 'queued' AND c.attempts < 3
       AND (c.attempt_at IS NULL OR c.attempt_at < pg_catalog.now() - interval '1 hour')
       AND app.operation_confirmation_blocker(i) IS NULL
     ORDER BY c.attempt_at NULLS FIRST, c.requested_at
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 10), 1), 50)
     FOR UPDATE OF c SKIP LOCKED
  ), claimed AS (
    UPDATE public.purchase_operation_confirmation c SET attempt_at = pg_catalog.now()
      FROM due WHERE c.id = due.id
    RETURNING c.id, c.branch_id, c.invoice_id
  )
  SELECT x.id, x.branch_id, b.company_id, b.cnpj::text, i.access_key, bc.encrypted_pfx, bc.encrypted_password
    FROM claimed x
    JOIN public.purchase_invoice i ON i.id = x.invoice_id
    JOIN public.branch b ON b.id = x.branch_id
    JOIN public.branch_certificate bc ON bc.branch_id = x.branch_id AND bc.deleted_at IS NULL;
END;
$$;

CREATE FUNCTION app.dfe_confirmation_result(p_confirmation_id uuid, p_registered boolean, p_protocol text, p_message text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dfe_worker();
  PERFORM app.finish_operation_confirmation(p_confirmation_id, p_registered, p_protocol, p_message, false);
END;
$$;

-- Confirmação pedida na tela: confere a permissão e a nota, deixa o pedido na fila em nome de quem
-- pediu e devolve o que a API precisa para enviar agora. Se a Sefaz não responder, a rotina reenvia.
CREATE FUNCTION app.operation_confirmation_target(p_invoice_id uuid, p_environment smallint)
RETURNS TABLE (
  confirmation_id uuid, access_key text, cnpj text, company_id uuid, encrypted_pfx bytea, encrypted_password bytea
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_blocker text;
  v_id uuid;
BEGIN
  PERFORM app.require_invoice_branch(v_invoice.branch_id);
  IF EXISTS (SELECT 1 FROM public.purchase_operation_confirmation c
              WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL AND c.status = 'confirmed') THEN
    RAISE EXCEPTION 'A operação desta nota já foi confirmada.' USING ERRCODE = 'FA322', DETAIL = pg_catalog.format('purchase_invoice %s.', v_invoice.id);
  END IF;
  v_blocker := app.operation_confirmation_blocker(v_invoice);
  IF v_blocker = 'checkin' THEN
    RAISE EXCEPTION 'A confirmação da operação só pode ser enviada depois da conferência da nota.'
      USING ERRCODE = 'FA320', DETAIL = pg_catalog.format('purchase_invoice %s.', v_invoice.id);
  END IF;
  IF v_blocker IS NOT NULL OR v_invoice.environment IS DISTINCT FROM p_environment THEN
    RAISE EXCEPTION 'Esta nota não pode ter a operação confirmada.'
      USING ERRCODE = 'FA321', DETAIL = COALESCE(v_blocker, 'environment');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.branch_certificate bc
     WHERE bc.branch_id = v_invoice.branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()
  ) THEN
    RAISE EXCEPTION 'A filial não tem certificado digital válido.'
      USING ERRCODE = 'FA943', DETAIL = pg_catalog.format('Filial %s.', v_invoice.branch_id);
  END IF;
  INSERT INTO public.purchase_operation_confirmation (economic_group_id, branch_id, invoice_id, auto, requested_by, attempt_at)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, false, app.current_user_id(), pg_catalog.now())
  ON CONFLICT (invoice_id) WHERE deleted_at IS NULL
  DO UPDATE SET status = 'queued', auto = false, requested_by = app.current_user_id(), requested_at = pg_catalog.now(),
                attempts = 0, attempt_at = pg_catalog.now(), message = NULL
  RETURNING id INTO v_id;
  RETURN QUERY
    SELECT v_id, v_invoice.access_key, b.cnpj::text, b.company_id, bc.encrypted_pfx, bc.encrypted_password
      FROM public.branch b
      JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
     WHERE b.id = v_invoice.branch_id;
END;
$$;

-- Resposta da Sefaz à confirmação pedida na tela.
CREATE FUNCTION app.record_operation_confirmation(p_invoice_id uuid, p_registered boolean, p_protocol text, p_message text)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_id uuid;
BEGIN
  PERFORM app.require_invoice_branch(v_invoice.branch_id);
  SELECT c.id INTO v_id FROM public.purchase_operation_confirmation c
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL AND c.status = 'queued' AND c.requested_by = app.current_user_id();
  IF v_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Confirmação da nota %s.', v_invoice.id);
  END IF;
  PERFORM app.finish_operation_confirmation(v_id, p_registered, p_protocol, p_message, true);
END;
$$;

-- Situação da confirmação da nota, para a etapa do fluxo da entrada.
CREATE FUNCTION app.purchase_operation_confirmation(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_row public.purchase_operation_confirmation;
  v_blocker text;
  v_manage boolean;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL;
  v_manage := FOUND AND app.has_permission('purchases.manage', v_invoice.branch_id);
  IF v_invoice.id IS NULL OR NOT (v_manage OR app.has_permission('purchases.view', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_row FROM public.purchase_operation_confirmation c WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;
  v_blocker := app.operation_confirmation_blocker(v_invoice);
  RETURN pg_catalog.jsonb_build_object(
    'status', v_row.status,
    'auto', COALESCE(v_row.auto, false),
    'requested_at', v_row.requested_at,
    'requested_by_name', (SELECT u.name FROM public.user_account u WHERE u.id = v_row.requested_by),
    'attempts', COALESCE(v_row.attempts, 0),
    'message', v_row.message,
    'protocol', v_row.protocol,
    'confirmed_at', v_row.confirmed_at,
    'blocker', CASE WHEN v_row.status = 'confirmed' THEN NULL ELSE v_blocker END,
    'deadline', COALESCE(v_invoice.authorized_at, v_invoice.issued_at) + interval '180 days',
    'auto_enabled', EXISTS (SELECT 1 FROM public.branch_dfe_sync y
                             WHERE y.branch_id = v_invoice.branch_id AND y.deleted_at IS NULL AND y.auto_confirmation),
    'has_certificate', EXISTS (SELECT 1 FROM public.branch_certificate bc
                                WHERE bc.branch_id = v_invoice.branch_id AND bc.deleted_at IS NULL AND bc.valid_to > pg_catalog.now()),
    'can_confirm', v_manage AND v_blocker IS NULL AND v_row.status IS DISTINCT FROM 'confirmed');
END;
$$;

-- Situação por filial: também a confirmação automática.
DROP FUNCTION app.dfe_sync_status();
CREATE FUNCTION app.dfe_sync_status()
RETURNS TABLE (
  branch_id uuid, branch_name text, enabled boolean, has_certificate boolean, certificate_valid_to timestamptz,
  last_run_at timestamptz, next_run_at timestamptz, last_status text, last_message text, last_error text,
  waiting_awareness bigint, can_manage boolean,
  nfse_last_run_at timestamptz, nfse_next_run_at timestamptz, nfse_last_status text, nfse_last_message text,
  nfse_last_error text, auto_awareness boolean, sefaz_environment smallint, last_nsu text, max_nsu text,
  auto_confirmation boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(s.enabled, false), bc.id IS NOT NULL AND bc.valid_to > pg_catalog.now(), bc.valid_to,
         s.last_run_at, s.next_run_at, s.last_status, s.last_message, s.last_error,
         (SELECT pg_catalog.count(*) FROM public.purchase_invoice_summary ps
           WHERE ps.branch_id = b.id AND ps.deleted_at IS NULL AND ps.invoice_id IS NULL AND ps.awareness_at IS NULL
             AND ps.situation = 1),
         app.has_permission('fiscal.certificate', b.id),
         s.nfse_last_run_at, s.nfse_next_run_at, s.nfse_last_status, s.nfse_last_message, s.nfse_last_error,
         COALESCE(s.auto_awareness, false), s.nsu_environment, s.last_nsu, s.max_nsu,
         COALESCE(s.auto_confirmation, false)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = app.current_user_group()
    LEFT JOIN public.branch_dfe_sync s ON s.branch_id = b.id AND s.deleted_at IS NULL
    LEFT JOIN public.branch_certificate bc ON bc.branch_id = b.id AND bc.deleted_at IS NULL
   WHERE b.deleted_at IS NULL
     AND (app.has_permission('fiscal.view', b.id) OR app.has_permission('fiscal.certificate', b.id))
   ORDER BY b.name
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_dfe_auto_confirmation(uuid, boolean), app.dfe_claim_confirmations(smallint, integer),
  app.dfe_confirmation_result(uuid, boolean, text, text), app.operation_confirmation_target(uuid, smallint),
  app.record_operation_confirmation(uuid, boolean, text, text), app.purchase_operation_confirmation(uuid),
  app.dfe_sync_status()
  TO farmaerp_app;
