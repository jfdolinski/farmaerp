-- Up Migration

-- Controle das plaquinhas da loja: quantas há, quais estão disponíveis, em uso, não voltaram, se
-- perderam ou estragaram.
--   1. A situação é calculada na leitura, sem rotina: em uso é a presa a um orçamento que ainda vale;
--      "não voltou" é a do orçamento que venceu sem virar venda, até alguém dizer que ela está na loja
--      (seen_at) ou ela sair em outro orçamento. Nenhuma plaquinha vira perdida sozinha.
--   2. Perdida ou danificada é marcada por alguém, com observação, e deixa de ser "active": a lista que
--      desce para o PDV (app.pdv_fiscal_data) continua a mesma, só com as ativas.
--   3. Conferência: a pessoa informa as que estão na loja e o banco aponta as que faltam.
--   4. Histórico por plaquinha, gravado por trigger.

ALTER TABLE quote_card
  ADD COLUMN condition text NOT NULL DEFAULT 'ok'
    CONSTRAINT quote_card_condition_check CHECK (condition IN ('ok', 'lost', 'damaged')),
  ADD COLUMN condition_note text,
  -- Última vez que alguém confirmou a plaquinha na loja (vazio: vale o cadastro).
  ADD COLUMN seen_at timestamptz,
  ADD CONSTRAINT quote_card_condition_active_check CHECK (condition = 'ok' OR NOT active),
  ADD CONSTRAINT quote_card_condition_note_check CHECK (
    condition_note IS NULL
    OR (condition <> 'ok' AND btrim(condition_note) <> '' AND pg_catalog.char_length(condition_note) <= 200)
  );

-- O último orçamento de cada plaquinha.
CREATE INDEX quote_card_last_idx ON quote (branch_id, card_number, quoted_at DESC)
  WHERE card_number IS NOT NULL AND deleted_at IS NULL;

CREATE TABLE quote_card_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  quote_card_id uuid NOT NULL REFERENCES quote_card (id),
  -- registered: cadastrada; checked: vista na loja; found: voltou a ficar disponível; lost / damaged:
  -- perdida / danificada; off: desligada; deleted: excluída.
  kind text NOT NULL CONSTRAINT quote_card_event_kind_check CHECK (kind IN (
    'registered', 'checked', 'found', 'lost', 'damaged', 'off', 'deleted'
  )),
  note text CONSTRAINT quote_card_event_note_check CHECK (note IS NULL OR (btrim(note) <> '' AND pg_catalog.char_length(note) <= 200)),
  -- Na perda, o último orçamento em que ela saiu.
  quote_id uuid REFERENCES quote (id),
  user_id uuid REFERENCES user_account (id),
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX quote_card_event_card_idx ON quote_card_event (quote_card_id, occurred_at DESC);
CREATE INDEX quote_card_event_economic_group_id_idx ON quote_card_event (economic_group_id);
CREATE INDEX quote_card_event_branch_idx ON quote_card_event (branch_id);
CREATE INDEX quote_card_event_quote_idx ON quote_card_event (quote_id);
CREATE INDEX quote_card_event_user_idx ON quote_card_event (user_id);
CALL app.apply_table_standard('public.quote_card_event');
CREATE TRIGGER block_history_update BEFORE UPDATE ON quote_card_event
  FOR EACH ROW EXECUTE FUNCTION app.block_history_update();
CREATE POLICY quote_card_event_select ON quote_card_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_quote_card_event WITH (security_invoker = true) AS
  SELECT * FROM quote_card_event WHERE deleted_at IS NULL;
GRANT SELECT ON quote_card_event, v_quote_card_event TO farmaerp_app;

-- As que já existem começam o histórico pelo cadastro.
INSERT INTO quote_card_event (economic_group_id, branch_id, quote_card_id, kind, occurred_at)
SELECT economic_group_id, branch_id, id, 'registered', created_at FROM quote_card WHERE deleted_at IS NULL;

CREATE FUNCTION app.record_quote_card_event() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  event_kind text;
  last_quote uuid;
BEGIN
  event_kind := CASE
    WHEN TG_OP = 'INSERT' THEN 'registered'
    WHEN NEW.deleted_at IS NOT NULL AND OLD.deleted_at IS NULL THEN 'deleted'
    WHEN NEW.condition <> 'ok' AND (NEW.condition IS DISTINCT FROM OLD.condition OR NEW.condition_note IS DISTINCT FROM OLD.condition_note)
      THEN NEW.condition
    WHEN OLD.active AND NOT NEW.active THEN 'off'
    WHEN NEW.active AND NOT OLD.active THEN 'found'
    WHEN NEW.seen_at IS DISTINCT FROM OLD.seen_at THEN 'checked'
  END;
  IF event_kind IS NULL THEN
    RETURN NULL;
  END IF;
  IF event_kind = 'lost' THEN
    SELECT q.id INTO last_quote FROM public.quote q
     WHERE q.branch_id = NEW.branch_id AND q.card_number = NEW.number AND q.deleted_at IS NULL
     ORDER BY q.quoted_at DESC LIMIT 1;
  END IF;
  INSERT INTO public.quote_card_event (economic_group_id, branch_id, quote_card_id, kind, note, quote_id, user_id, updated_by)
  VALUES (NEW.economic_group_id, NEW.branch_id, NEW.id, event_kind,
          CASE WHEN event_kind IN ('lost', 'damaged') THEN NEW.condition_note END, last_quote, app.current_user_id(), app.current_user_id());
  RETURN NULL;
END;
$$;
CREATE TRIGGER record_event AFTER INSERT OR UPDATE ON quote_card
  FOR EACH ROW EXECUTE FUNCTION app.record_quote_card_event();

-- Conferir a plaquinha na loja não muda nada no PDV: só desce de novo o que o PDV recebe.
CREATE OR REPLACE FUNCTION app.track_quote_card() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'UPDATE' AND (NEW.label, NEW.active, NEW.deleted_at) IS NOT DISTINCT FROM (OLD.label, OLD.active, OLD.deleted_at) THEN
    RETURN NULL;
  END IF;
  PERFORM app.mark_sync_change('fiscal', NEW.branch_id, NEW.economic_group_id, NEW.branch_id);
  RETURN NULL;
END;
$$;

-- Situação de agora de cada plaquinha da filial e o orçamento em que ela está (ou de que não voltou).
-- Interna: quem chama confere a permissão.
CREATE FUNCTION app.quote_card_states(p_branch_id uuid)
RETURNS TABLE (card_id uuid, card_number integer, state text, quote_id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT qc.id, qc.number,
         CASE WHEN qc.condition <> 'ok' THEN qc.condition
              WHEN NOT qc.active THEN 'off'
              WHEN last.id IS NULL THEN 'available'
              WHEN last.expires_at > pg_catalog.now() THEN 'in_use'
              ELSE 'not_returned' END,
         last.id
    FROM public.quote_card qc
    LEFT JOIN LATERAL (
      SELECT q.id, q.status, q.quoted_at, q.expires_at
        FROM public.quote q
       WHERE q.branch_id = qc.branch_id AND q.card_number = qc.number AND q.deleted_at IS NULL
       ORDER BY q.quoted_at DESC LIMIT 1
    ) last ON last.status IN ('open', 'expired')
          AND (last.expires_at > pg_catalog.now() OR last.quoted_at > COALESCE(qc.seen_at, qc.created_at))
   WHERE qc.branch_id = p_branch_id AND qc.deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION app.quote_cards(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_branch_permission('sales.quote_cards', p_branch_id);
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', qc.id, 'number', qc.number, 'label', qc.label, 'active', qc.active, 'updated_at', qc.updated_at,
             'state', s.state, 'note', qc.condition_note,
             -- Quem marcou a situação e quando (perdida, danificada ou desligada).
             'marked_at', marked.occurred_at, 'marked_by', marked.user_name,
             'open_quote', CASE WHEN q.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
               'code', q.code, 'quoted_at', q.quoted_at, 'expires_at', q.expires_at, 'seller_name', u.name) END) ORDER BY qc.number)
      FROM app.quote_card_states(p_branch_id) s
      JOIN public.quote_card qc ON qc.id = s.card_id
      LEFT JOIN public.quote q ON q.id = s.quote_id
      LEFT JOIN public.user_account u ON u.id = q.seller_id
      LEFT JOIN LATERAL (
        SELECT e.occurred_at, eu.name AS user_name
          FROM public.quote_card_event e LEFT JOIN public.user_account eu ON eu.id = e.user_id
         WHERE e.quote_card_id = qc.id AND e.kind = s.state AND e.deleted_at IS NULL
         ORDER BY e.occurred_at DESC, e.id DESC LIMIT 1
      ) marked ON s.state IN ('lost', 'damaged', 'off')), '[]'::jsonb);
END;
$$;

-- Ligar de novo é o mesmo que dizer que ela está na loja.
CREATE OR REPLACE FUNCTION app.update_quote_card(p_id uuid, p_label text, p_active boolean, p_delete boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  card public.quote_card;
  back boolean;
BEGIN
  SELECT * INTO card FROM public.quote_card qc
   WHERE qc.id = p_id AND qc.deleted_at IS NULL AND qc.economic_group_id = app.current_user_group() FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('quote_card %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('sales.quote_cards', card.branch_id);
  back := COALESCE(p_active, false) AND NOT card.active;
  UPDATE public.quote_card
     SET label = NULLIF(btrim(COALESCE(p_label, '')), ''),
         active = COALESCE(p_active, active),
         condition = CASE WHEN back THEN 'ok' ELSE condition END,
         condition_note = CASE WHEN back THEN NULL ELSE condition_note END,
         seen_at = CASE WHEN back THEN pg_catalog.now() ELSE seen_at END,
         deleted_at = CASE WHEN p_delete THEN pg_catalog.now() END,
         updated_by = app.current_user_id()
   WHERE id = card.id;
END;
$$;

-- Marca a plaquinha: na loja ('ok'), perdida ('lost') ou danificada ('damaged'), com observação.
CREATE FUNCTION app.set_quote_card_condition(p_id uuid, p_condition text, p_note text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  card public.quote_card;
  clean_note text := NULLIF(btrim(COALESCE(p_note, '')), '');
BEGIN
  SELECT * INTO card FROM public.quote_card qc
   WHERE qc.id = p_id AND qc.deleted_at IS NULL AND qc.economic_group_id = app.current_user_group() FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('quote_card %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('sales.quote_cards', card.branch_id);
  IF p_condition IS NULL OR p_condition NOT IN ('ok', 'lost', 'damaged') OR pg_catalog.char_length(clean_note) > 200 THEN
    RAISE EXCEPTION 'A situação ou a observação da plaquinha é inválida.'
      USING ERRCODE = 'FA400', DETAIL = pg_catalog.format('Situação %s.', p_condition);
  END IF;
  UPDATE public.quote_card
     SET condition = p_condition,
         condition_note = CASE WHEN p_condition <> 'ok' THEN clean_note END,
         active = p_condition = 'ok',
         seen_at = CASE WHEN p_condition = 'ok' THEN pg_catalog.now() ELSE seen_at END,
         updated_by = app.current_user_id()
   WHERE id = card.id;
END;
$$;

-- Lista da conferência: de 1 a 9999 números, cada um de 1 a 9999.
CREATE FUNCTION app.require_quote_card_numbers(p_numbers integer[]) RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF p_numbers IS NULL OR pg_catalog.cardinality(p_numbers) NOT BETWEEN 1 AND 9999
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(p_numbers) AS n WHERE n IS NULL OR n NOT BETWEEN 1 AND 9999) THEN
    RAISE EXCEPTION 'A lista de plaquinhas da conferência é inválida.'
      USING ERRCODE = 'FA411', DETAIL = pg_catalog.format('%s números.', pg_catalog.cardinality(p_numbers));
  END IF;
END;
$$;

-- Conferência, só a prévia: as que faltam (disponíveis ou que não voltaram e não foram vistas), as
-- perdidas que apareceram, as vistas que estão fora de uso, as sem cadastro e quantas estão em uso.
CREATE FUNCTION app.preview_quote_card_check(p_branch_id uuid, p_numbers integer[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  result jsonb;
BEGIN
  PERFORM app.require_branch_permission('sales.quote_cards', p_branch_id);
  PERFORM app.require_quote_card_numbers(p_numbers);
  WITH typed AS (SELECT DISTINCT n FROM pg_catalog.unnest(p_numbers) AS n),
  card AS (
    SELECT s.card_id, s.card_number, s.state, t.n IS NOT NULL AS seen
      FROM app.quote_card_states(p_branch_id) s LEFT JOIN typed t ON t.n = s.card_number
  )
  SELECT pg_catalog.jsonb_build_object(
           'present', pg_catalog.count(*) FILTER (WHERE c.seen),
           'in_use', pg_catalog.count(*) FILTER (WHERE NOT c.seen AND c.state = 'in_use'),
           'missing', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.card_id, 'number', c.card_number)
             ORDER BY c.card_number) FILTER (WHERE NOT c.seen AND c.state IN ('available', 'not_returned')), '[]'::jsonb),
           'found', COALESCE(pg_catalog.jsonb_agg(c.card_number ORDER BY c.card_number)
             FILTER (WHERE c.seen AND c.state = 'lost'), '[]'::jsonb),
           'out_of_use', COALESCE(pg_catalog.jsonb_agg(c.card_number ORDER BY c.card_number)
             FILTER (WHERE c.seen AND c.state IN ('damaged', 'off')), '[]'::jsonb),
           'unknown', COALESCE((
             SELECT pg_catalog.jsonb_agg(t.n ORDER BY t.n) FROM typed t
              WHERE NOT EXISTS (SELECT 1 FROM card k WHERE k.card_number = t.n)), '[]'::jsonb))
    INTO result
    FROM card c;
  RETURN result;
END;
$$;

-- Conferência confirmada: as vistas ficam conferidas (a perdida que apareceu volta a ficar disponível)
-- e, das que a prévia mostrou (p_missing), viram perdidas as que ainda faltam. Vazio: só confere.
CREATE FUNCTION app.confirm_quote_card_check(p_branch_id uuid, p_numbers integer[], p_missing uuid[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  checked integer;
  lost integer;
BEGIN
  PERFORM app.require_branch_permission('sales.quote_cards', p_branch_id);
  PERFORM app.require_quote_card_numbers(p_numbers);
  UPDATE public.quote_card qc
     SET condition = 'lost', condition_note = 'Não estava na conferência.', active = false, updated_by = app.current_user_id()
    FROM app.quote_card_states(p_branch_id) s
   WHERE qc.id = s.card_id AND qc.deleted_at IS NULL AND s.state IN ('available', 'not_returned')
     AND qc.id = ANY (COALESCE(p_missing, '{}'::uuid[])) AND NOT (qc.number = ANY (p_numbers));
  GET DIAGNOSTICS lost = ROW_COUNT;
  UPDATE public.quote_card qc
     SET condition = CASE WHEN qc.condition = 'lost' THEN 'ok' ELSE qc.condition END,
         condition_note = CASE WHEN qc.condition = 'lost' THEN NULL ELSE qc.condition_note END,
         active = qc.active OR qc.condition = 'lost',
         seen_at = pg_catalog.now(),
         updated_by = app.current_user_id()
   WHERE qc.branch_id = p_branch_id AND qc.deleted_at IS NULL AND qc.number = ANY (p_numbers);
  GET DIAGNOSTICS checked = ROW_COUNT;
  RETURN pg_catalog.jsonb_build_object('checked', checked, 'lost', lost);
END;
$$;

-- Histórico da plaquinha, do mais novo para o mais antigo.
CREATE FUNCTION app.quote_card_history(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  card public.quote_card;
BEGIN
  SELECT * INTO card FROM public.quote_card qc
   WHERE qc.id = p_id AND qc.deleted_at IS NULL AND qc.economic_group_id = app.current_user_group();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('quote_card %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('sales.quote_cards', card.branch_id);
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'kind', e.kind, 'at', e.occurred_at, 'note', e.note, 'user_name', e.user_name, 'quote_code', e.code)
             ORDER BY e.occurred_at DESC, e.id DESC)
      FROM (
        SELECT ev.id, ev.kind, ev.occurred_at, ev.note, u.name AS user_name, q.code
          FROM public.quote_card_event ev
          LEFT JOIN public.user_account u ON u.id = ev.user_id
          LEFT JOIN public.quote q ON q.id = ev.quote_id
         WHERE ev.quote_card_id = card.id AND ev.deleted_at IS NULL
         ORDER BY ev.occurred_at DESC, ev.id DESC LIMIT 200
      ) e), '[]'::jsonb);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_quote_card_condition(uuid, text, text), app.preview_quote_card_check(uuid, integer[]),
  app.confirm_quote_card_check(uuid, integer[], uuid[]), app.quote_card_history(uuid) TO farmaerp_app;
