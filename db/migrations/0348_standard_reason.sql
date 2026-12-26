-- Up Migration

-- Motivos padrão (pedido de 26/12): um cadastro só para os motivos que as telas pedem.
--   * Cada motivo diz em que telas aparece (`places`; '*' vale para todas) e em quais já vem marcado
--     (`default_places`, um por tela). O código da tela mora na aplicação (`motivos-padrao/places.ts`):
--     aqui só o formato é conferido, para uma tela nova não precisar de migration.
--   * Sem grupo: motivo das telas da Plataforma, só do administrador dela.
--   * Não é apagado, só desativado. O que já foi gravado com o motivo é texto e não muda.

CREATE TABLE standard_reason (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid REFERENCES economic_group (id),
  reason text NOT NULL CONSTRAINT standard_reason_text_check CHECK (reason = pg_catalog.btrim(reason) AND pg_catalog.length(reason) BETWEEN 3 AND 255),
  places text[] NOT NULL CONSTRAINT standard_reason_places_check CHECK (
    pg_catalog.cardinality(places) BETWEEN 1 AND 200
    AND pg_catalog.array_position(places, NULL) IS NULL
    -- Um código por posição, sem espaço dentro.
    AND pg_catalog.string_to_array(pg_catalog.array_to_string(places, ' '), ' ') = places
    AND pg_catalog.array_to_string(places, ' ') ~ '^(\*|[a-z_]+(\.[a-z_]+)*( [a-z_]+(\.[a-z_]+)*)*)$'),
  default_places text[] NOT NULL DEFAULT '{}' CONSTRAINT standard_reason_default_places_check CHECK (
    pg_catalog.cardinality(default_places) <= 200
    AND pg_catalog.array_position(default_places, NULL) IS NULL
    -- Um código por posição, sem espaço dentro.
    AND pg_catalog.string_to_array(pg_catalog.array_to_string(default_places, ' '), ' ') = default_places
    AND pg_catalog.array_to_string(default_places, ' ') ~ '^([a-z_]+(\.[a-z_]+)*( [a-z_]+(\.[a-z_]+)*)*)?$'
    AND (places = ARRAY['*'] OR default_places <@ places)),
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX standard_reason_key ON standard_reason (economic_group_id, pg_catalog.lower(reason)) NULLS NOT DISTINCT WHERE deleted_at IS NULL;
CREATE INDEX standard_reason_economic_group_id_idx ON standard_reason (economic_group_id);
CALL app.apply_table_standard('public.standard_reason');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON standard_reason
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'deleted_at');
-- Em maiúsculas, como o que se digita nas telas.
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON standard_reason
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('reason');
CREATE POLICY standard_reason_select ON standard_reason FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_standard_reason WITH (security_invoker = true) AS SELECT * FROM standard_reason WHERE deleted_at IS NULL;
GRANT SELECT ON standard_reason, v_standard_reason TO farmaerp_app;

INSERT INTO permission (code, module, name) VALUES
  ('reasons.manage', 'Administração', 'Cadastrar os motivos padrão');

-- De quem é o cadastro: o grupo de quem está logado ou a Plataforma (nulo), só para o administrador dela.
CREATE FUNCTION app.standard_reason_scope(p_platform boolean, p_manage boolean) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF COALESCE(p_platform, false) THEN
    PERFORM app.require_platform_admin();
    RETURN NULL;
  END IF;
  IF app.current_user_group() IS NULL OR (p_manage AND NOT app.has_permission_anywhere('reasons.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Motivos padrão sem reasons.manage.';
  END IF;
  RETURN app.current_user_group();
END;
$$;

-- Para os campos das telas: só os ativos. Todo usuário do grupo lê, porque quem pede o motivo é a tela dele.
CREATE FUNCTION app.standard_reasons(p_platform boolean)
RETURNS TABLE (reason text, places text[], default_places text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.standard_reason_scope(p_platform, false);
BEGIN
  RETURN QUERY
  SELECT r.reason, r.places, r.default_places FROM public.standard_reason r
   WHERE r.economic_group_id IS NOT DISTINCT FROM v_group AND r.active AND r.deleted_at IS NULL
   ORDER BY r.reason;
END;
$$;

-- Para o cadastro: ativos e desativados.
CREATE FUNCTION app.list_standard_reasons(p_platform boolean)
RETURNS TABLE (id uuid, reason text, places text[], default_places text[], active boolean, updated_at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.standard_reason_scope(p_platform, true);
BEGIN
  RETURN QUERY
  SELECT r.id, r.reason, r.places, r.default_places, r.active, r.updated_at FROM public.standard_reason r
   WHERE r.economic_group_id IS NOT DISTINCT FROM v_group AND r.deleted_at IS NULL
   ORDER BY r.reason;
END;
$$;

-- Inclui (p_id nulo) ou altera. Marcar como padrão numa tela tira a marca do motivo que era o padrão dela.
CREATE FUNCTION app.save_standard_reason(p_platform boolean, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.standard_reason_scope(p_platform, true);
  v_places text[];
  v_defaults text[];
  v_active boolean;
  v_saved uuid;
BEGIN
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_data -> 'places') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(p_data -> 'defaultPlaces') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(p_data -> 'active') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'Os dados do motivo padrão são inválidos.' USING ERRCODE = 'FA438', DETAIL = 'Formato do pedido.';
  END IF;
  v_places := ARRAY(SELECT DISTINCT x FROM pg_catalog.jsonb_array_elements_text(p_data -> 'places') AS t(x) ORDER BY x);
  v_defaults := ARRAY(SELECT DISTINCT x FROM pg_catalog.jsonb_array_elements_text(p_data -> 'defaultPlaces') AS t(x) ORDER BY x);
  v_active := (p_data ->> 'active')::boolean;
  -- Um de cada vez no mesmo cadastro: dois ao mesmo tempo deixariam dois padrões na mesma tela.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('standard_reason:' || COALESCE(v_group::text, 'platform'), 0));
  BEGIN
    IF p_id IS NULL THEN
      INSERT INTO public.standard_reason (economic_group_id, reason, places, default_places, active)
      VALUES (v_group, app.clean_text(p_data ->> 'reason'), v_places, v_defaults, v_active)
      RETURNING id INTO v_saved;
    ELSE
      UPDATE public.standard_reason r
         SET reason = app.clean_text(p_data ->> 'reason'), places = v_places, default_places = v_defaults, active = v_active
       WHERE r.id = p_id AND r.economic_group_id IS NOT DISTINCT FROM v_group AND r.deleted_at IS NULL
      RETURNING r.id INTO v_saved;
      IF v_saved IS NULL THEN
        RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('standard_reason %s.', p_id);
      END IF;
    END IF;
  EXCEPTION
    WHEN unique_violation THEN
      RAISE EXCEPTION 'Já existe um motivo padrão com este texto.' USING ERRCODE = 'FA437';
    WHEN not_null_violation OR check_violation THEN
      RAISE EXCEPTION 'Os dados do motivo padrão são inválidos.' USING ERRCODE = 'FA438', DETAIL = SQLERRM;
  END;
  IF v_active THEN
    UPDATE public.standard_reason r
       SET default_places = ARRAY(SELECT p FROM pg_catalog.unnest(r.default_places) AS t(p) WHERE p <> ALL (v_defaults) ORDER BY p)
     WHERE r.economic_group_id IS NOT DISTINCT FROM v_group AND r.id <> v_saved AND r.deleted_at IS NULL
       AND r.default_places && v_defaults;
  END IF;
  RETURN v_saved;
END;
$$;

-- Motivos comuns para começar. Só a sangria, o suprimento e a entrada da plataforma já vêm marcados: nos
-- outros (nota fiscal, estoque, financeiro), um motivo já preenchido viraria registro sem valor.
CREATE FUNCTION app.create_default_reasons(p_group_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.standard_reason (economic_group_id, reason, places, default_places)
  SELECT p_group_id, d.reason, pg_catalog.string_to_array(d.places, ' '), pg_catalog.string_to_array(d.defaults, ' ')
    FROM (VALUES
      ('ERRO DE DIGITAÇÃO', 'payable.change stock.movement stock.batch stock.reverse purchase.reverse purchase.fraction credit.due_date cash.informed product.price', ''),
      ('LANÇAMENTO EM DUPLICIDADE', 'payable.delete payable.reversal expense.cancel stock.reverse purchase.discard purchase.cancel purchase.remove purchase.entry_delete agreement.invoice_cancel', ''),
      ('PAGAMENTO NÃO REALIZADO', 'payable.reversal', ''),
      ('NEGOCIADO COM O FORNECEDOR', 'payable.change purchase.cost_release purchase.checkin_accept', ''),
      ('PEDIDO DO CLIENTE', 'credit.due_date credit.renegotiate credit.limit whatsapp.optout separation.cancel', ''),
      ('ATRASO NO PAGAMENTO', 'credit.status', ''),
      ('PAGAMENTO EM DIA', 'credit.status credit.limit', ''),
      ('TAXA DE ENTREGA', 'credit.debit', ''),
      ('PRODUTO VENCIDO', 'stock.movement purchase.return', ''),
      ('PRODUTO AVARIADO', 'stock.movement purchase.return sale.return', ''),
      ('CONFERÊNCIA DE ESTOQUE', 'stock.movement stock.release', ''),
      ('FALTA NA ENTREGA', 'purchase.checkin_accept', ''),
      ('NOTA DE OUTRA FILIAL', 'purchase.discard purchase.remove', ''),
      ('NÃO SE APLICA A ESTA FILIAL', 'onboarding.exempt', ''),
      ('PREÇO DA CONCORRÊNCIA', 'product.price discount.create', ''),
      ('PROMOÇÃO DO FORNECEDOR', 'discount.create discount.promotions', ''),
      ('PRODUTO FORA DE LINHA', 'product.status', ''),
      ('CONTADOR DISPENSOU A CORREÇÃO', 'purchase.correction_dismiss', ''),
      ('TAREFA NÃO É MAIS NECESSÁRIA', 'task.cancel', ''),
      ('FORA DA POLÍTICA DA LOJA', 'release.deny', ''),
      ('PRODUTO SEM FORNECEDOR', 'request.dismiss', ''),
      ('RECONFERÊNCIA DO CAIXA', 'cash.informed cash.reopen', ''),
      ('APARELHO EM MANUTENÇÃO', 'terminal.action', ''),
      ('APARELHO PERDIDO OU ROUBADO', 'terminal.action', ''),
      ('CLIENTE DESISTIU DA COMPRA', 'nfce.cancel nfe.cancel sale.return separation.cancel', ''),
      ('ERRO NA DIGITAÇÃO DOS PRODUTOS', 'nfce.cancel nfe.cancel', ''),
      ('FALHA NA NUMERAÇÃO DA NOTA', 'fiscal.void', ''),
      ('PRODUTO COM DEFEITO', 'sale.return', ''),
      ('PRODUTO EM FALTA', 'separation.cancel', ''),
      ('NOTA DE ENTRADA AINDA NÃO LANÇADA', 'controlled.pending', ''),
      ('ENVELOPE DO COFRE', 'cash.withdrawal', 'cash.withdrawal'),
      ('FUNDO DE TROCO', 'cash.supply', 'cash.supply')
    ) AS d(reason, places, defaults)
   WHERE p_group_id IS NOT NULL
  UNION ALL
  SELECT NULL, d.reason, ARRAY['platform.enter'], d.defaults
    FROM (VALUES
      ('CONFIGURAÇÃO INICIAL', ARRAY['platform.enter']),
      ('SUPORTE PEDIDO PELO CLIENTE', '{}'::text[])
    ) AS d(reason, defaults)
   WHERE p_group_id IS NULL
  ON CONFLICT DO NOTHING;
$$;

CREATE FUNCTION app.create_default_reasons_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.create_default_reasons(NEW.id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER create_default_reasons AFTER INSERT ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.create_default_reasons_trigger();

SELECT app.create_default_reasons(NULL);
SELECT app.create_default_reasons(g.id) FROM economic_group g WHERE g.deleted_at IS NULL;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.standard_reasons(boolean), app.list_standard_reasons(boolean),
  app.save_standard_reason(boolean, uuid, jsonb) TO farmaerp_app;
