-- Up Migration

-- A despesa programada é lançada assim que a programação é salva.
--   * A geração de uma programação vira uma função só, usada pela rotina diária e por quem salva: as
--     regras são as mesmas (mês atual e o seguinte com vencimento a até 35 dias, uma vez por mês).
--   * app.program_expense salva e lança na mesma transação, e diz os vencimentos lançados.

-- Lança o que falta de uma programação; devolve os vencimentos lançados. Quem chama já segura a linha.
-- Não é liberada para a aplicação.
CREATE FUNCTION app.generate_schedule_expenses(s public.expense_schedule, p_today date) RETURNS date[]
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_month date;
  v_due date;
  v_allocations jsonb;
  v_id uuid;
  v_dates date[] := '{}'::date[];
BEGIN
  IF s.deleted_at IS NOT NULL OR NOT s.is_active
     OR NOT EXISTS (SELECT 1 FROM public.expense_type t WHERE t.id = s.type_id AND t.deleted_at IS NULL AND t.is_active)
     OR NOT EXISTS (SELECT 1 FROM public.supplier p WHERE p.id = s.supplier_id AND p.deleted_at IS NULL)
     OR NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = s.branch_id AND b.deleted_at IS NULL) THEN
    RETURN v_dates;
  END IF;
  FOR i IN 0..1 LOOP
    v_month := (pg_catalog.date_trunc('month', p_today) + pg_catalog.make_interval(months => i))::date;
    v_due := app.expense_due_date(v_month, s.due_day);
    CONTINUE WHEN v_month < s.starts_on OR (s.ends_on IS NOT NULL AND v_month > s.ends_on) OR v_due > p_today + 35;
    CONTINUE WHEN EXISTS (SELECT 1 FROM public.expense e WHERE e.schedule_id = s.id AND e.competence = v_month AND e.deleted_at IS NULL);
    -- Filial do rateio que saiu do grupo: o custo fica todo na filial que paga.
    v_allocations := s.allocations;
    IF pg_catalog.jsonb_array_length(v_allocations) = 0 OR EXISTS (
         SELECT 1 FROM pg_catalog.jsonb_array_elements(v_allocations) a
          WHERE NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = (a ->> 'branch')::uuid AND b.deleted_at IS NULL)) THEN
      v_allocations := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('branch', s.branch_id, 'percent', 100));
    END IF;
    INSERT INTO public.expense (economic_group_id, branch_id, type_id, supplier_id, description, competence, amount, schedule_id, amount_pending)
    VALUES (s.economic_group_id, s.branch_id, s.type_id, s.supplier_id, s.description, v_month, s.amount, s.id, s.amount_kind = 'variable')
    RETURNING id INTO v_id;
    INSERT INTO public.expense_allocation (economic_group_id, expense_id, branch_id, percent, amount)
    SELECT s.economic_group_id, v_id, a.branch_id, a.percent,
           CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
                THEN s.amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                ELSE a.rounded END
      FROM (SELECT (x.value ->> 'branch')::uuid AS branch_id, (x.value ->> 'percent')::numeric AS percent, x.ordinality AS ord,
                   pg_catalog.round(s.amount * (x.value ->> 'percent')::numeric / 100, 2) AS rounded
              FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS x(value, ordinality)) a;
    INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, due_date, amount)
    VALUES (s.economic_group_id, s.branch_id, v_id, s.supplier_id, 1, v_due, s.amount);
    INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind)
    VALUES (s.economic_group_id, s.branch_id, v_id, 'generated');
    v_dates := v_dates || v_due;
  END LOOP;
  RETURN v_dates;
END;
$$;

CREATE OR REPLACE FUNCTION app.generate_scheduled_expenses(p_today date) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  s public.expense_schedule;
  v_count integer := 0;
BEGIN
  PERFORM app.require_expense_worker();
  FOR s IN
    SELECT x.* FROM public.expense_schedule x
     WHERE x.deleted_at IS NULL AND x.is_active
     ORDER BY x.id
     FOR UPDATE OF x
  LOOP
    v_count := v_count + pg_catalog.cardinality(app.generate_schedule_expenses(s, p_today));
  END LOOP;
  RETURN v_count;
END;
$$;

-- Salva a programação (mesmas regras e permissões de app.save_expense_schedule) e já lança as
-- despesas que faltam: {id, due_dates: [aaaa-mm-dd]}.
CREATE FUNCTION app.program_expense(p_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid := app.save_expense_schedule(p_id, p_data);
  s public.expense_schedule;
BEGIN
  SELECT x.* INTO s FROM public.expense_schedule x WHERE x.id = v_id;
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'due_dates',
    pg_catalog.to_jsonb(app.generate_schedule_expenses(s, (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date)));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.program_expense(uuid, jsonb) TO farmaerp_app;
