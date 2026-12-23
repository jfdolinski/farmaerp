-- Up Migration

-- Implantação de filiais, primeira etapa: as despesas obrigatórias.
--   * O tipo de despesa pode ser obrigatório para as filiais do grupo (nenhum nasce assim).
--   * Cada filial precisa de uma programação valendo neste mês para cada tipo obrigatório, ou de uma
--     dispensa com motivo ("não se aplica"). Despesa avulsa não conta: não garante o mês seguinte.
--   * A situação segue as mesmas regras da geração mensal (app.generate_scheduled_expenses): o que
--     está vigente aqui é o que a rotina gera.
-- Tudo pela permissão expenses.configure na filial.

ALTER TABLE expense_type ADD COLUMN is_required boolean NOT NULL DEFAULT false;
-- A view com SELECT * congela as colunas: recria para mostrar a nova.
CREATE OR REPLACE VIEW v_expense_type WITH (security_invoker = true) AS SELECT * FROM expense_type WHERE deleted_at IS NULL;

-- Dispensa de um tipo obrigatório numa filial (ex.: aluguel, com imóvel próprio). Desfazer é a
-- exclusão lógica; dispensar de novo cria outra linha.
CREATE TABLE expense_exemption (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  type_id uuid NOT NULL REFERENCES expense_type (id),
  reason text NOT NULL CONSTRAINT expense_exemption_reason_check CHECK (btrim(reason) <> '' AND length(reason) <= 200),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX expense_exemption_economic_group_id_idx ON expense_exemption (economic_group_id);
CREATE INDEX expense_exemption_type_id_idx ON expense_exemption (type_id);
CREATE UNIQUE INDEX expense_exemption_key ON expense_exemption (branch_id, type_id) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.expense_exemption');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_exemption
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'type_id', 'reason');
CREATE POLICY expense_exemption_select ON expense_exemption FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.configure'))::uuid[]));
CREATE VIEW v_expense_exemption WITH (security_invoker = true) AS SELECT * FROM expense_exemption WHERE deleted_at IS NULL;

-- Filiais que ficam com o custo de uma programação: as do rateio ou, sem rateio (ou com filial do
-- rateio que saiu do grupo), a que paga. É a mesma regra da geração mensal.
CREATE FUNCTION app.expense_schedule_branches(p_branch_id uuid, p_allocations jsonb) RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
           WHEN pg_catalog.jsonb_array_length(p_allocations) = 0 OR EXISTS (
             SELECT 1 FROM pg_catalog.jsonb_array_elements(p_allocations) a
              WHERE NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = (a ->> 'branch')::uuid AND b.deleted_at IS NULL))
           THEN ARRAY[p_branch_id]
           ELSE (SELECT pg_catalog.array_agg((a ->> 'branch')::uuid) FROM pg_catalog.jsonb_array_elements(p_allocations) a)
         END
$$;

-- A programação que vale (ou valia) neste mês desfaz a dispensa: se ela acabar depois, a despesa
-- volta a faltar em vez de ficar dispensada em silêncio.
CREATE FUNCTION app.clear_expense_exemption() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_month date := pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_row public.expense_schedule;
BEGIN
  FOR i IN 1..(CASE WHEN TG_OP = 'UPDATE' THEN 2 ELSE 1 END) LOOP
    IF i = 1 THEN v_row := NEW; ELSE v_row := OLD; END IF;
    CONTINUE WHEN v_row.deleted_at IS NOT NULL OR NOT v_row.is_active OR v_row.starts_on > v_month OR v_row.ends_on < v_month;
    UPDATE public.expense_exemption x SET deleted_at = pg_catalog.now()
     WHERE x.type_id = v_row.type_id AND x.deleted_at IS NULL
       AND x.branch_id = ANY (app.expense_schedule_branches(v_row.branch_id, v_row.allocations));
  END LOOP;
  RETURN NULL;
END;
$$;
CREATE TRIGGER clear_expense_exemption AFTER INSERT OR UPDATE ON expense_schedule
  FOR EACH ROW EXECUTE FUNCTION app.clear_expense_exemption();

-- Situação das despesas obrigatórias, filial a filial, nas filiais em que a pessoa configura
-- despesas. Em cada item, status:
--   current  valendo neste mês e nos dois seguintes;
--   ending   vale neste mês, mas a cobertura termina nele ou no próximo (ends_on);
--   exempt   não se aplica (reason);
--   missing  falta: cause diz se nunca teve (never), venceu (expired), foi desativada (inactive) ou
--            ainda não começou (future).
-- paid_by é a filial que paga, quando é outra. Fornecedor e valor não saem daqui.
CREATE FUNCTION app.branch_onboarding() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('expenses.configure');
  v_month date := pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_next date := (v_month + INTERVAL '1 month')::date;
  v_after date := (v_month + INTERVAL '2 months')::date;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Implantação de filiais sem expenses.configure.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'month', pg_catalog.to_char(v_month, 'YYYY-MM'),
    'branches', COALESCE((
      WITH cover AS (
        SELECT s.type_id, k.branch_id, s.branch_id AS payer_id, s.starts_on, s.ends_on, s.is_active
          FROM public.expense_schedule s
          JOIN public.supplier p ON p.id = s.supplier_id AND p.deleted_at IS NULL
          JOIN public.branch pb ON pb.id = s.branch_id AND pb.deleted_at IS NULL
         CROSS JOIN LATERAL pg_catalog.unnest(app.expense_schedule_branches(s.branch_id, s.allocations)) AS k(branch_id)
         WHERE s.economic_group_id = v_group AND s.deleted_at IS NULL
      ), item AS (
        SELECT b.id AS branch_id, t.id AS type_id, t.name AS type_name, c.*, x.reason,
               CASE WHEN c.now_ok AND c.next_ok AND c.after_ok THEN 'current'
                    WHEN c.now_ok THEN 'ending'
                    WHEN x.reason IS NOT NULL THEN 'exempt'
                    ELSE 'missing' END AS status
          FROM public.branch b
         CROSS JOIN public.expense_type t
         CROSS JOIN LATERAL (
           SELECT COALESCE(pg_catalog.bool_or(v.is_active AND v.starts_on <= v_month AND COALESCE(v.ends_on >= v_month, true)), false) AS now_ok,
                  COALESCE(pg_catalog.bool_or(v.is_active AND v.starts_on <= v_next AND COALESCE(v.ends_on >= v_next, true)), false) AS next_ok,
                  COALESCE(pg_catalog.bool_or(v.is_active AND v.starts_on <= v_after AND COALESCE(v.ends_on >= v_after, true)), false) AS after_ok,
                  pg_catalog.min(v.starts_on) FILTER (WHERE v.is_active AND v.starts_on > v_month) AS next_start,
                  pg_catalog.max(v.ends_on) FILTER (WHERE v.is_active AND v.ends_on < v_month) AS last_end,
                  COALESCE(pg_catalog.bool_or(NOT v.is_active), false) AS has_inactive,
                  COALESCE(pg_catalog.bool_or(v.payer_id = b.id AND v.is_active AND v.starts_on <= v_month AND COALESCE(v.ends_on >= v_month, true)), false) AS own,
                  (SELECT pg_catalog.min(pb.name) FROM cover o JOIN public.branch pb ON pb.id = o.payer_id
                    WHERE o.type_id = t.id AND o.branch_id = b.id AND o.is_active AND o.starts_on <= v_month
                      AND COALESCE(o.ends_on >= v_month, true)) AS payer
             FROM cover v WHERE v.type_id = t.id AND v.branch_id = b.id) c
          -- A dispensa anterior a uma programação que já valeu não conta mais.
          LEFT JOIN public.expense_exemption x ON x.branch_id = b.id AND x.type_id = t.id AND x.deleted_at IS NULL
           AND NOT EXISTS (
             SELECT 1 FROM cover v
              WHERE v.type_id = t.id AND v.branch_id = b.id AND v.is_active AND v.starts_on <= v_month
                AND COALESCE(v.ends_on >= pg_catalog.date_trunc('month', x.created_at AT TIME ZONE 'America/Sao_Paulo')::date, true))
         WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL
           AND t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.is_active AND t.is_required
      )
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', b.id, 'name', b.name, 'company', c.trade_name,
               'created_on', (b.created_at AT TIME ZONE 'America/Sao_Paulo')::date,
               'expenses', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'type_id', i.type_id, 'type_name', i.type_name, 'status', i.status,
                          'cause', CASE WHEN i.status <> 'missing' THEN NULL
                                        WHEN i.next_start IS NOT NULL THEN 'future'
                                        WHEN i.last_end IS NOT NULL THEN 'expired'
                                        WHEN i.has_inactive THEN 'inactive'
                                        ELSE 'never' END,
                          'starts_on', CASE WHEN i.status = 'missing' THEN pg_catalog.to_char(i.next_start, 'YYYY-MM') END,
                          'ends_on', CASE WHEN i.status = 'ending' THEN pg_catalog.to_char(CASE WHEN i.next_ok THEN v_next ELSE v_month END, 'YYYY-MM')
                                          WHEN i.status = 'missing' THEN pg_catalog.to_char(i.last_end, 'YYYY-MM') END,
                          'paid_by', CASE WHEN i.now_ok AND NOT i.own THEN i.payer END,
                          'reason', CASE WHEN i.status = 'exempt' THEN i.reason END)
                        ORDER BY pg_catalog.lower(i.type_name))
                   FROM item i WHERE i.branch_id = b.id), '[]'::jsonb)) ORDER BY b.name, b.id)
        FROM public.branch b JOIN public.company c ON c.id = b.company_id AND c.deleted_at IS NULL
       WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Dispensa um tipo obrigatório numa filial (p_reason) ou desfaz a dispensa (p_reason nulo).
CREATE FUNCTION app.set_expense_exemption(p_branch_id uuid, p_type_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_reason text := pg_catalog.btrim(p_reason);
  v_month date := pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  IF p_branch_id IS NULL OR v_group IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.configure', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.configure na filial %s.', p_branch_id);
  END IF;
  -- Segura o tipo: duas pessoas dispensando ao mesmo tempo entram uma de cada vez.
  PERFORM 1 FROM public.expense_type t
    WHERE t.id = p_type_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL
      AND (p_reason IS NULL OR (t.is_active AND t.is_required)) FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_type obrigatório %s.', p_type_id);
  END IF;
  IF p_reason IS NOT NULL THEN
    IF v_reason = '' OR pg_catalog.length(v_reason) > 200 THEN
      RAISE EXCEPTION 'Informe o motivo desta ação.' USING ERRCODE = 'FA302', DETAIL = 'Motivo da dispensa da despesa, de 1 a 200 caracteres.';
    END IF;
    IF EXISTS (
      SELECT 1 FROM public.expense_schedule s
        JOIN public.supplier p ON p.id = s.supplier_id AND p.deleted_at IS NULL
        JOIN public.branch pb ON pb.id = s.branch_id AND pb.deleted_at IS NULL
       WHERE s.economic_group_id = v_group AND s.type_id = p_type_id AND s.deleted_at IS NULL AND s.is_active
         AND s.starts_on <= v_month AND COALESCE(s.ends_on >= v_month, true)
         AND p_branch_id = ANY (app.expense_schedule_branches(s.branch_id, s.allocations))) THEN
      RAISE EXCEPTION 'Esta despesa já tem cadastro vigente nesta filial.' USING ERRCODE = 'FA397', DETAIL = 'Dispensa com programação valendo.';
    END IF;
  END IF;
  UPDATE public.expense_exemption x SET deleted_at = pg_catalog.now()
   WHERE x.branch_id = p_branch_id AND x.type_id = p_type_id AND x.deleted_at IS NULL;
  IF p_reason IS NOT NULL THEN
    INSERT INTO public.expense_exemption (economic_group_id, branch_id, type_id, reason) VALUES (v_group, p_branch_id, p_type_id, v_reason);
  END IF;
END;
$$;

-- O tipo ganha a marca de obrigatório. p_data: name, isActive e isRequired (sem ela, fica como está).
CREATE OR REPLACE FUNCTION app.save_expense_type(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_name text := pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_data ->> 'name', ''), '\s+', ' ', 'g'));
  v_active boolean;
  v_required boolean;
  v_id uuid;
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('expenses.configure') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Tipo de despesa sem expenses.configure.';
  END IF;
  IF pg_catalog.length(v_name) NOT BETWEEN 1 AND 60
     OR (p_data ? 'isActive' AND pg_catalog.jsonb_typeof(p_data -> 'isActive') <> 'boolean')
     OR (p_data ? 'isRequired' AND pg_catalog.jsonb_typeof(p_data -> 'isRequired') <> 'boolean') THEN
    RAISE EXCEPTION 'Os dados do tipo de despesa são inválidos.' USING ERRCODE = 'FA271', DETAIL = 'Nome ou situação do tipo.';
  END IF;
  v_active := COALESCE((p_data ->> 'isActive')::boolean, true);
  v_required := (p_data ->> 'isRequired')::boolean;
  IF EXISTS (SELECT 1 FROM public.expense_type t
              WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND pg_catalog.lower(t.name) = pg_catalog.lower(v_name)
                AND t.id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'Já existe um tipo de despesa com este nome.' USING ERRCODE = 'FA270', DETAIL = 'Nome repetido no grupo.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.expense_type (economic_group_id, name, is_active, is_required)
    VALUES (v_group, v_name, v_active, COALESCE(v_required, false)) RETURNING id INTO v_id;
  ELSE
    UPDATE public.expense_type t SET name = v_name, is_active = v_active, is_required = COALESCE(v_required, t.is_required)
     WHERE t.id = p_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL
    RETURNING t.id INTO v_id;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_type %s.', p_id);
    END IF;
  END IF;
  RETURN v_id;
END;
$$;

-- As opções das telas dizem quais tipos são obrigatórios.
CREATE OR REPLACE FUNCTION app.expense_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.current_user_group();
  v_view uuid[] := app.expense_view_branches();
  v_configure boolean := app.has_permission_anywhere('expenses.configure');
BEGIN
  IF v_group IS NULL OR (pg_catalog.cardinality(v_view) = 0 AND NOT v_configure) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Despesas: sem expenses.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'can_configure', v_configure,
    'types', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', t.id, 'name', t.name, 'is_active', t.is_active, 'is_required', t.is_required,
               'expenses', (SELECT pg_catalog.count(*) FROM public.expense e WHERE e.type_id = t.id AND e.deleted_at IS NULL))
               ORDER BY pg_catalog.lower(t.name))
        FROM public.expense_type t WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL), '[]'::jsonb),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name,
               'can_view', b.id = ANY (v_view),
               'can_manage', app.has_permission('expenses.manage', b.id),
               'can_configure', app.has_permission('expenses.configure', b.id),
               'can_pay', app.has_permission('payables.pay', b.id)) ORDER BY b.name)
        FROM public.branch b JOIN public.company c ON c.id = b.company_id
       WHERE c.economic_group_id = v_group AND b.deleted_at IS NULL AND c.deleted_at IS NULL), '[]'::jsonb),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'name', s.name) ORDER BY pg_catalog.lower(s.name))
        FROM (SELECT s0.id, COALESCE(NULLIF(s0.trade_name, ''), s0.legal_name) AS name
                FROM public.supplier s0 WHERE s0.economic_group_id = v_group AND s0.deleted_at IS NULL
               ORDER BY 2 LIMIT 3000) s), '[]'::jsonb));
END;
$function$;

GRANT SELECT ON expense_exemption, v_expense_exemption TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.branch_onboarding(), app.set_expense_exemption(uuid, uuid, text) TO farmaerp_app;
