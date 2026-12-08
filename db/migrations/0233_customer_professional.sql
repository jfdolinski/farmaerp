-- Up Migration

-- Médicos do cliente e pacientes do profissional (pedido de 08/12).
-- Quando a venda de controlado tem cliente cadastrado e o prescritor da receita está no cadastro de
-- profissionais (mesmo conselho, número e UF), o banco liga os dois. A ligação guarda a primeira e a
-- última receita e quantas foram. O prescritor cadastrado depois também liga as receitas antigas.
-- A retaguarda mostra "Médicos" no cliente e "Pacientes" no profissional; o caixa recebe os
-- prescritores do cliente para sugerir primeiro na receita.

CREATE TABLE customer_professional (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  health_professional_id uuid NOT NULL REFERENCES health_professional (id),
  first_prescribed_at timestamptz NOT NULL,
  last_prescribed_at timestamptz NOT NULL,
  prescriptions integer NOT NULL DEFAULT 1 CONSTRAINT customer_professional_prescriptions_check CHECK (prescriptions > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT customer_professional_dates_check CHECK (first_prescribed_at <= last_prescribed_at)
);
CREATE UNIQUE INDEX customer_professional_key ON customer_professional (customer_id, health_professional_id)
  WHERE deleted_at IS NULL;
CREATE INDEX customer_professional_professional_idx ON customer_professional (health_professional_id);
CREATE INDEX customer_professional_economic_group_id_idx ON customer_professional (economic_group_id);
CALL app.apply_table_standard('public.customer_professional');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_professional
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'customer_id', 'health_professional_id');
-- Quem vê clientes vê a ligação (o nome do cliente já é dado que ele vê).
CREATE POLICY customer_professional_select ON customer_professional FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('customers.view')
                  OR app.has_permission_anywhere('customers.manage')));
CREATE VIEW v_customer_professional WITH (security_invoker = true) AS
  SELECT * FROM customer_professional WHERE deleted_at IS NULL;
GRANT SELECT ON customer_professional, v_customer_professional TO farmaerp_app;

-- Liga (ou soma mais uma receita) cliente e profissional.
CREATE FUNCTION app.link_customer_professional(
  p_group_id uuid, p_customer_id uuid, p_professional_id uuid, p_at timestamptz, p_count integer DEFAULT 1,
  p_first_at timestamptz DEFAULT NULL
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.customer_professional (economic_group_id, customer_id, health_professional_id,
                                            first_prescribed_at, last_prescribed_at, prescriptions)
  VALUES (p_group_id, p_customer_id, p_professional_id, COALESCE(p_first_at, p_at), p_at, p_count)
  ON CONFLICT (customer_id, health_professional_id) WHERE deleted_at IS NULL DO UPDATE
     SET first_prescribed_at = LEAST(customer_professional.first_prescribed_at, excluded.first_prescribed_at),
         last_prescribed_at = GREATEST(customer_professional.last_prescribed_at, excluded.last_prescribed_at),
         prescriptions = customer_professional.prescriptions + excluded.prescriptions,
         updated_at = pg_catalog.now();
  -- O caixa recebe o cliente de novo, com o prescritor na lista.
  PERFORM app.mark_sync_change('customer', p_customer_id, p_group_id, NULL);
END;
$$;

-- Profissional do cadastro com o conselho, número e UF da receita.
CREATE FUNCTION app.professional_for_prescription(p_group_id uuid, p_council text, p_number text, p_state text)
RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT hp.id FROM public.health_professional hp
   WHERE hp.economic_group_id = p_group_id AND hp.deleted_at IS NULL
     AND hp.council = p_council AND hp.state = p_state
     AND pg_catalog.upper(pg_catalog.ltrim(hp.registration, '0')) = pg_catalog.upper(pg_catalog.ltrim(p_number, '0'))
$$;

-- Receita completa gravada com a venda: liga o cliente da venda ao prescritor.
CREATE FUNCTION app.controlled_dispensing_link() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  customer uuid;
  sold timestamptz;
  professional uuid;
BEGIN
  IF NEW.status <> 'complete' OR NEW.prescriber_number IS NULL THEN
    RETURN NULL;
  END IF;
  SELECT s.customer_id, s.sold_at INTO customer, sold FROM public.sale s WHERE s.id = NEW.sale_id;
  professional := app.professional_for_prescription(NEW.economic_group_id, NEW.prescriber_council, NEW.prescriber_number, NEW.prescriber_state);
  IF customer IS NOT NULL AND professional IS NOT NULL THEN
    PERFORM app.link_customer_professional(NEW.economic_group_id, customer, professional, COALESCE(sold, NEW.created_at));
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER controlled_dispensing_link AFTER INSERT ON controlled_dispensing
  FOR EACH ROW EXECUTE FUNCTION app.controlled_dispensing_link();

-- Prescritor cadastrado depois da venda (no caixa ou na retaguarda): liga as receitas que já existem.
CREATE FUNCTION app.health_professional_link() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  pair record;
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' AND (NEW.council, NEW.registration, NEW.state) IS NOT DISTINCT FROM (OLD.council, OLD.registration, OLD.state) THEN
    RETURN NULL;
  END IF;
  FOR pair IN
    SELECT s.customer_id, pg_catalog.min(s.sold_at) AS first_at, pg_catalog.max(s.sold_at) AS last_at, pg_catalog.count(*)::integer AS total
      FROM public.controlled_dispensing d
      JOIN public.sale s ON s.id = d.sale_id
     WHERE d.economic_group_id = NEW.economic_group_id AND d.deleted_at IS NULL AND d.status = 'complete'
       AND s.customer_id IS NOT NULL
       AND d.prescriber_council = NEW.council AND d.prescriber_state = NEW.state
       AND pg_catalog.upper(pg_catalog.ltrim(d.prescriber_number, '0')) = pg_catalog.upper(pg_catalog.ltrim(NEW.registration, '0'))
       AND NOT EXISTS (SELECT 1 FROM public.customer_professional cp
                        WHERE cp.customer_id = s.customer_id AND cp.health_professional_id = NEW.id AND cp.deleted_at IS NULL)
     GROUP BY s.customer_id
  LOOP
    PERFORM app.link_customer_professional(NEW.economic_group_id, pair.customer_id, NEW.id, pair.last_at, pair.total, pair.first_at);
  END LOOP;
  RETURN NULL;
END;
$$;
CREATE TRIGGER health_professional_link AFTER INSERT OR UPDATE ON health_professional
  FOR EACH ROW EXECUTE FUNCTION app.health_professional_link();

-- Carga das receitas que já existem.
INSERT INTO customer_professional (economic_group_id, customer_id, health_professional_id,
                                   first_prescribed_at, last_prescribed_at, prescriptions)
SELECT d.economic_group_id, s.customer_id, hp.id, min(s.sold_at), max(s.sold_at), count(*)::integer
  FROM controlled_dispensing d
  JOIN sale s ON s.id = d.sale_id
  JOIN health_professional hp ON hp.economic_group_id = d.economic_group_id AND hp.deleted_at IS NULL
   AND hp.council = d.prescriber_council AND hp.state = d.prescriber_state
   AND upper(ltrim(hp.registration, '0')) = upper(ltrim(d.prescriber_number, '0'))
 WHERE d.deleted_at IS NULL AND d.status = 'complete' AND s.customer_id IS NOT NULL
 GROUP BY d.economic_group_id, s.customer_id, hp.id;

-- Médicos do cliente (aba da retaguarda).
CREATE FUNCTION app.customer_professionals(p_customer_id uuid)
RETURNS TABLE (
  id uuid, name text, council text, registration text, state text, specialty text, active boolean,
  first_prescribed_at timestamptz, last_prescribed_at timestamptz, prescriptions integer
)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT hp.id, hp.name, hp.council, hp.registration, hp.state::text, hp.specialty, hp.active,
         cp.first_prescribed_at, cp.last_prescribed_at, cp.prescriptions
    FROM public.v_customer_professional cp
    JOIN public.v_health_professional hp ON hp.id = cp.health_professional_id
   WHERE cp.customer_id = p_customer_id
   ORDER BY cp.last_prescribed_at DESC, hp.name
$$;

-- Pacientes do profissional (aba da retaguarda): só para quem vê clientes.
CREATE FUNCTION app.professional_patients(p_professional_id uuid)
RETURNS TABLE (
  id uuid, code bigint, name text, first_prescribed_at timestamptz, last_prescribed_at timestamptz, prescriptions integer
)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = ''
AS $$
  SELECT c.id, c.code, c.name, cp.first_prescribed_at, cp.last_prescribed_at, cp.prescriptions
    FROM public.v_customer_professional cp
    JOIN public.v_customer c ON c.id = cp.customer_id
   WHERE cp.health_professional_id = p_professional_id
   ORDER BY cp.last_prescribed_at DESC, c.name
   LIMIT 500
$$;

-- O caixa recebe os prescritores do cliente (lista de ids, o mais recente primeiro).
CREATE OR REPLACE FUNCTION app.pdv_customer_data(p_terminal_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN c.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'code', c.code, 'person_type', c.person_type, 'name', c.name, 'trade_name', c.trade_name,
           'document', c.document, 'birth_date', c.birth_date, 'phone', c.phone, 'email', c.email,
           'postal_code', c.postal_code, 'street', c.street, 'street_number', c.street_number,
           'complement', c.complement, 'district', c.district, 'city', c.city, 'city_code', c.city_code,
           'state', c.state,
           'state_registration', c.state_registration,
           'ie_indicator', app.customer_ie_indicator(c.ie_indicator, c.state_registration),
           'customer_group_id', c.customer_group_id,
           -- Endereços e telefones (o principal primeiro), para a entrega escolher sem internet.
           'addresses', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
                      'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
                      'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
               FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
           'phones', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
                      ORDER BY p.is_primary DESC, p.created_at, p.id)
               FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           'abc_curve', (
             SELECT a.curve FROM public.customer_abc a
              WHERE a.customer_id = c.id AND a.deleted_at IS NULL
                AND a.branch_id = (SELECT t.branch_id FROM public.terminal t WHERE t.id = p_terminal_id)
           ),
           'agreements', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'agreement_id', a.id, 'name', a.name, 'registration', ca.registration,
                      'credit_limit', ca.credit_limit, 'used', app.agreement_used(c.id, a.id)) ORDER BY a.name)
               FROM public.customer_agreement ca
               JOIN public.agreement a ON a.id = ca.agreement_id AND a.deleted_at IS NULL
              WHERE ca.customer_id = c.id AND ca.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Prescritores das receitas do cliente (o mais recente primeiro), sugeridos na próxima receita.
           'prescribers', COALESCE((
             SELECT pg_catalog.jsonb_agg(cp.health_professional_id ORDER BY cp.last_prescribed_at DESC, cp.health_professional_id)
               FROM public.customer_professional cp
               JOIN public.health_professional hp ON hp.id = cp.health_professional_id AND hp.deleted_at IS NULL AND hp.active
              WHERE cp.customer_id = c.id AND cp.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states(a.id),
                      'dependents', COALESCE((
                        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                 'id', d.id, 'name', d.name, 'relationship', d.relationship) ORDER BY d.name, d.id)
                          FROM public.customer_dependent d
                         WHERE d.customer_id = c.id AND d.credit_allowed AND d.deleted_at IS NULL
                      ), '[]'::jsonb))
               FROM public.credit_account a WHERE a.customer_id = c.id AND a.deleted_at IS NULL
           )
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.pdv_customer_cache cc
      ON cc.customer_id = ids.id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    LEFT JOIN public.customer c ON c.id = ids.id AND c.deleted_at IS NULL
     AND c.economic_group_id = (
       SELECT co.economic_group_id FROM public.terminal t
         JOIN public.branch b ON b.id = t.branch_id JOIN public.company co ON co.id = b.company_id
        WHERE t.id = p_terminal_id)
     AND (cc.id IS NOT NULL OR app.credit_has_debt(ids.id))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.customer_professionals(uuid), app.professional_patients(uuid) TO farmaerp_app;
