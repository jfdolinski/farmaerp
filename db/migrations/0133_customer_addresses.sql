-- Up Migration

-- D1 (controle de entregas): o cliente tem vários endereços (Casa, Trabalho, Outro) e vários
-- telefones (Celular, Casa, Trabalho, Outro, com a marca de WhatsApp), cada lista com um principal.
--   * O endereço e o telefone que o cliente já tinha viram os principais.
--   * Os campos do cadastro do cliente (rua, CEP, telefone...) continuam e espelham o principal: a
--     NF-e, o Flow e as telas que já leem esses campos seguem iguais. Quem grava nesses campos
--     (cadastro, PDV, pedido do Flow) atualiza o principal.
--   * Base de CEPs da rede: CEP -> rua, bairro, cidade (IBGE) e UF, para preencher o endereço só com
--     o CEP e achar a rua pelo nome. Nasce com os endereços já cadastrados e cresce com as consultas
--     da API ao ViaCEP (só o CEP, ou a rua com a cidade, sai do sistema).

CREATE TABLE customer_address (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  label text NOT NULL CONSTRAINT customer_address_label_check CHECK (label IN ('home', 'work', 'other')),
  postal_code text CONSTRAINT customer_address_postal_code_check CHECK (postal_code ~ '^[0-9]{8}$'),
  street text NOT NULL CONSTRAINT customer_address_street_check CHECK (pg_catalog.length(pg_catalog.btrim(street)) BETWEEN 1 AND 150),
  street_number text CONSTRAINT customer_address_number_check CHECK (pg_catalog.length(pg_catalog.btrim(street_number)) BETWEEN 1 AND 20),
  complement text CONSTRAINT customer_address_complement_check CHECK (pg_catalog.length(pg_catalog.btrim(complement)) BETWEEN 1 AND 100),
  district text CONSTRAINT customer_address_district_check CHECK (pg_catalog.length(pg_catalog.btrim(district)) BETWEEN 1 AND 100),
  city text NOT NULL CONSTRAINT customer_address_city_check CHECK (pg_catalog.length(pg_catalog.btrim(city)) BETWEEN 1 AND 100),
  city_code text CONSTRAINT customer_address_city_code_check CHECK (city_code ~ '^[0-9]{7}$'),
  state char(2) NOT NULL CONSTRAINT customer_address_state_check CHECK (state IN (
    'AC', 'AL', 'AP', 'AM', 'BA', 'CE', 'DF', 'ES', 'GO', 'MA', 'MT', 'MS', 'MG', 'PA', 'PB', 'PR', 'PE', 'PI', 'RJ', 'RN', 'RS',
    'RO', 'RR', 'SC', 'SP', 'SE', 'TO')),
  -- Ponto de referência para o entregador ("portão azul", "ao lado da padaria").
  reference text CONSTRAINT customer_address_reference_check CHECK (pg_catalog.length(pg_catalog.btrim(reference)) BETWEEN 1 AND 200),
  is_primary boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX customer_address_primary_key ON customer_address (customer_id) WHERE is_primary AND deleted_at IS NULL;
CREATE INDEX customer_address_customer_idx ON customer_address (customer_id) WHERE deleted_at IS NULL;
CREATE INDEX customer_address_economic_group_id_idx ON customer_address (economic_group_id);
CALL app.apply_table_standard('public.customer_address');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_address
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'customer_id');
CREATE POLICY customer_address_select ON customer_address FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage')));
CREATE VIEW v_customer_address WITH (security_invoker = true) AS SELECT * FROM customer_address WHERE deleted_at IS NULL;
GRANT SELECT ON customer_address, v_customer_address TO farmaerp_app;

CREATE TABLE customer_phone (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  customer_id uuid NOT NULL REFERENCES customer (id),
  label text NOT NULL CONSTRAINT customer_phone_label_check CHECK (label IN ('mobile', 'home', 'work', 'other')),
  number text NOT NULL CONSTRAINT customer_phone_number_check CHECK (number ~ '^[0-9]{10,11}$'),
  whatsapp boolean NOT NULL DEFAULT false,
  is_primary boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX customer_phone_primary_key ON customer_phone (customer_id) WHERE is_primary AND deleted_at IS NULL;
CREATE UNIQUE INDEX customer_phone_number_key ON customer_phone (customer_id, number) WHERE deleted_at IS NULL;
CREATE INDEX customer_phone_economic_group_id_idx ON customer_phone (economic_group_id);
CALL app.apply_table_standard('public.customer_phone');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON customer_phone
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'customer_id');
CREATE POLICY customer_phone_select ON customer_phone FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage')));
CREATE VIEW v_customer_phone WITH (security_invoker = true) AS SELECT * FROM customer_phone WHERE deleted_at IS NULL;
GRANT SELECT ON customer_phone, v_customer_phone TO farmaerp_app;

-- Base de CEPs da rede (dado público dos Correios: não é de nenhum cliente).
CREATE TABLE postal_code (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  postal_code text NOT NULL CONSTRAINT postal_code_code_check CHECK (postal_code ~ '^[0-9]{8}$'),
  street text CONSTRAINT postal_code_street_check CHECK (pg_catalog.length(pg_catalog.btrim(street)) BETWEEN 1 AND 150),
  district text CONSTRAINT postal_code_district_check CHECK (pg_catalog.length(pg_catalog.btrim(district)) BETWEEN 1 AND 100),
  city text NOT NULL CONSTRAINT postal_code_city_check CHECK (pg_catalog.length(pg_catalog.btrim(city)) BETWEEN 1 AND 100),
  city_code text CONSTRAINT postal_code_city_code_check CHECK (city_code ~ '^[0-9]{7}$'),
  state char(2) NOT NULL CONSTRAINT postal_code_state_check CHECK (state ~ '^[A-Z]{2}$'),
  -- De onde veio: consulta ao ViaCEP ou um endereço cadastrado no sistema.
  source text NOT NULL CONSTRAINT postal_code_source_check CHECK (source IN ('viacep', 'register')),
  street_search text GENERATED ALWAYS AS (app.normalize_search(street)) STORED,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX postal_code_code_key ON postal_code (postal_code) WHERE deleted_at IS NULL;
CREATE INDEX postal_code_city_idx ON postal_code (city_code) WHERE deleted_at IS NULL;
CREATE INDEX postal_code_street_trgm_idx ON postal_code USING gin (street_search ext.gin_trgm_ops) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.postal_code');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON postal_code
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('postal_code');
CREATE POLICY postal_code_select ON postal_code FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_postal_code WITH (security_invoker = true) AS SELECT * FROM postal_code WHERE deleted_at IS NULL;
GRANT SELECT ON postal_code, v_postal_code TO farmaerp_app;

-- ===== Espelho: o principal nos campos do cliente =====

-- Copia o endereço e o telefone principais para os campos do cliente (sem principal, ficam vazios).
CREATE FUNCTION app.customer_mirror_contacts(p_customer_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  a public.customer_address;
  p public.customer_phone;
BEGIN
  SELECT x.* INTO a FROM public.customer_address x WHERE x.customer_id = p_customer_id AND x.is_primary AND x.deleted_at IS NULL;
  SELECT x.* INTO p FROM public.customer_phone x WHERE x.customer_id = p_customer_id AND x.is_primary AND x.deleted_at IS NULL;
  PERFORM pg_catalog.set_config('app.customer_mirror', '1', true);
  UPDATE public.customer c
     SET postal_code = a.postal_code, street = a.street, street_number = a.street_number, complement = a.complement,
         district = a.district, city = a.city, city_code = a.city_code, state = a.state, phone = p.number
   WHERE c.id = p_customer_id
     AND (c.postal_code, c.street, c.street_number, c.complement, c.district, c.city, c.city_code, c.state, c.phone)
         IS DISTINCT FROM (a.postal_code, a.street, a.street_number, a.complement, a.district, a.city, a.city_code, a.state, p.number);
  PERFORM pg_catalog.set_config('app.customer_mirror', '', true);
END;
$$;

-- Endereço ou telefone mudou: o caixa recebe o cliente de novo (o principal vai para o cadastro pelas
-- funções de gravação, que chamam o espelho no fim).
CREATE FUNCTION app.customer_contact_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('customer', NEW.customer_id, NEW.economic_group_id, NULL);
  RETURN NULL;
END;
$$;
CREATE TRIGGER customer_address_changed AFTER INSERT OR UPDATE ON customer_address
  FOR EACH ROW EXECUTE FUNCTION app.customer_contact_changed();
CREATE TRIGGER customer_phone_changed AFTER INSERT OR UPDATE ON customer_phone
  FOR EACH ROW EXECUTE FUNCTION app.customer_contact_changed();

-- Quem grava direto nos campos do cliente (cadastro, PDV, pedido do Flow) atualiza o principal: o
-- endereço principal recebe o que veio (ou nasce como "Casa"); o telefone que veio vira o principal.
CREATE FUNCTION app.customer_flat_contact_changed() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  primary_address uuid;
BEGIN
  IF COALESCE(pg_catalog.current_setting('app.customer_mirror', true), '') = '1' THEN
    RETURN NULL;
  END IF;
  PERFORM pg_catalog.set_config('app.customer_mirror', '1', true);
  IF TG_OP = 'INSERT' OR (OLD.postal_code, OLD.street, OLD.street_number, OLD.complement, OLD.district, OLD.city, OLD.city_code, OLD.state)
       IS DISTINCT FROM (NEW.postal_code, NEW.street, NEW.street_number, NEW.complement, NEW.district, NEW.city, NEW.city_code, NEW.state) THEN
    SELECT x.id INTO primary_address FROM public.customer_address x
     WHERE x.customer_id = NEW.id AND x.is_primary AND x.deleted_at IS NULL;
    IF NEW.street IS NOT NULL AND NEW.city IS NOT NULL AND NEW.state IS NOT NULL THEN
      IF primary_address IS NULL THEN
        INSERT INTO public.customer_address (economic_group_id, customer_id, label, postal_code, street, street_number, complement,
                                             district, city, city_code, state, is_primary)
        VALUES (NEW.economic_group_id, NEW.id, 'home', NEW.postal_code, NEW.street, NEW.street_number, NEW.complement,
                NEW.district, NEW.city, NEW.city_code, NEW.state, true);
      ELSE
        UPDATE public.customer_address x
           SET postal_code = NEW.postal_code, street = NEW.street, street_number = NEW.street_number, complement = NEW.complement,
               district = NEW.district, city = NEW.city, city_code = NEW.city_code, state = NEW.state
         WHERE x.id = primary_address;
      END IF;
    ELSIF primary_address IS NOT NULL THEN
      -- Endereço apagado no cadastro: o principal sai.
      UPDATE public.customer_address x SET deleted_at = pg_catalog.clock_timestamp(), is_primary = false WHERE x.id = primary_address;
    END IF;
  END IF;
  IF (TG_OP = 'INSERT' OR OLD.phone IS DISTINCT FROM NEW.phone) AND NEW.phone IS NOT NULL THEN
    UPDATE public.customer_phone x SET is_primary = false
     WHERE x.customer_id = NEW.id AND x.is_primary AND x.number <> NEW.phone AND x.deleted_at IS NULL;
    UPDATE public.customer_phone x SET is_primary = true
     WHERE x.customer_id = NEW.id AND x.number = NEW.phone AND x.deleted_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.customer_phone (economic_group_id, customer_id, label, number, whatsapp, is_primary)
      VALUES (NEW.economic_group_id, NEW.id, CASE WHEN pg_catalog.length(NEW.phone) = 11 THEN 'mobile' ELSE 'home' END, NEW.phone,
              pg_catalog.length(NEW.phone) = 11, true);
    END IF;
  ELSIF TG_OP = 'UPDATE' AND OLD.phone IS NOT NULL AND NEW.phone IS NULL THEN
    UPDATE public.customer_phone x SET is_primary = false WHERE x.customer_id = NEW.id AND x.is_primary AND x.deleted_at IS NULL;
  END IF;
  PERFORM pg_catalog.set_config('app.customer_mirror', '', true);
  RETURN NULL;
END;
$$;
CREATE TRIGGER customer_flat_contact_changed
  AFTER INSERT OR UPDATE OF postal_code, street, street_number, complement, district, city, city_code, state, phone ON customer
  FOR EACH ROW EXECUTE FUNCTION app.customer_flat_contact_changed();

-- Os endereços e telefones de hoje viram os principais.
INSERT INTO customer_address (economic_group_id, customer_id, label, postal_code, street, street_number, complement, district, city,
                              city_code, state, is_primary)
SELECT c.economic_group_id, c.id, 'home', c.postal_code, pg_catalog.btrim(c.street), NULLIF(pg_catalog.btrim(c.street_number), ''),
       NULLIF(pg_catalog.btrim(c.complement), ''), NULLIF(pg_catalog.btrim(c.district), ''), pg_catalog.btrim(c.city), c.city_code, c.state, true
  FROM customer c
 WHERE c.deleted_at IS NULL AND NULLIF(pg_catalog.btrim(c.street), '') IS NOT NULL AND NULLIF(pg_catalog.btrim(c.city), '') IS NOT NULL
   AND c.state IS NOT NULL;
INSERT INTO customer_phone (economic_group_id, customer_id, label, number, whatsapp, is_primary)
SELECT c.economic_group_id, c.id, CASE WHEN pg_catalog.length(c.phone) = 11 THEN 'mobile' ELSE 'home' END, c.phone,
       pg_catalog.length(c.phone) = 11, true
  FROM customer c
 WHERE c.deleted_at IS NULL AND c.phone IS NOT NULL;

-- A base de CEPs nasce com os endereços já cadastrados (clientes, filiais e fornecedores).
INSERT INTO postal_code (postal_code, street, district, city, city_code, state, source)
SELECT DISTINCT ON (x.postal_code) x.postal_code, NULLIF(pg_catalog.btrim(x.street), ''), NULLIF(pg_catalog.btrim(x.district), ''),
       pg_catalog.btrim(x.city), x.city_code, x.state, 'register'
  FROM (
    SELECT postal_code, street, district, city, city_code, state, updated_at FROM customer WHERE deleted_at IS NULL
    UNION ALL SELECT postal_code, street, district, city, city_code, state, updated_at FROM branch WHERE deleted_at IS NULL
    UNION ALL SELECT postal_code, street, district, city, city_code, state, updated_at FROM supplier WHERE deleted_at IS NULL
  ) x
 WHERE x.postal_code ~ '^[0-9]{8}$' AND NULLIF(pg_catalog.btrim(x.city), '') IS NOT NULL AND x.state ~ '^[A-Z]{2}$'
   AND pg_catalog.length(pg_catalog.btrim(x.city)) <= 100 AND COALESCE(pg_catalog.length(pg_catalog.btrim(x.street)), 0) <= 150
   AND COALESCE(pg_catalog.length(pg_catalog.btrim(x.district)), 0) <= 100
 ORDER BY x.postal_code, x.updated_at DESC;

-- ===== Cadastro dos endereços e telefones =====

-- Endereços e telefones de um cliente, o principal primeiro.
CREATE FUNCTION app.customer_contacts(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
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
        FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb))
    FROM public.customer c
   WHERE c.id = p_customer_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
     AND (app.has_permission_anywhere('customers.view') OR app.has_permission_anywhere('customers.manage'))
$$;

-- Grava (inclui ou altera) um endereço do cliente do grupo. O primeiro endereço é o principal; marcar
-- outro como principal tira a marca do anterior. Devolve o id.
CREATE FUNCTION app.customer_address_write(p_group_id uuid, p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  saved uuid;
  make_primary boolean;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.customer c WHERE c.id = p_customer_id AND c.economic_group_id = p_group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'O endereço do cliente está incompleto ou inválido.' USING ERRCODE = 'FA676', DETAIL = 'Endereço fora do formato.';
  END IF;
  IF app.clean_text(p_data ->> 'street') IS NULL OR app.clean_text(p_data ->> 'city') IS NULL OR app.clean_text(p_data ->> 'state') IS NULL THEN
    RAISE EXCEPTION 'O endereço do cliente está incompleto ou inválido.' USING ERRCODE = 'FA676', DETAIL = 'Endereço sem rua, cidade ou UF.';
  END IF;
  make_primary := COALESCE((p_data ->> 'isPrimary')::boolean, false)
    OR NOT EXISTS (SELECT 1 FROM public.customer_address a WHERE a.customer_id = p_customer_id AND a.deleted_at IS NULL AND a.id IS DISTINCT FROM p_id);
  IF make_primary THEN
    UPDATE public.customer_address a SET is_primary = false
     WHERE a.customer_id = p_customer_id AND a.is_primary AND a.deleted_at IS NULL AND a.id IS DISTINCT FROM p_id;
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.customer_address (economic_group_id, customer_id, label, postal_code, street, street_number, complement, district,
                                         city, city_code, state, reference, is_primary)
    VALUES (p_group_id, p_customer_id, COALESCE(p_data ->> 'label', 'home'), app.clean_digits(p_data ->> 'postalCode'),
            app.clean_text(p_data ->> 'street'), app.clean_text(p_data ->> 'streetNumber'), app.clean_text(p_data ->> 'complement'),
            app.clean_text(p_data ->> 'district'), app.clean_text(p_data ->> 'city'), app.clean_digits(p_data ->> 'cityCode'),
            pg_catalog.upper(app.clean_text(p_data ->> 'state')), app.clean_text(p_data ->> 'reference'), make_primary)
    RETURNING id INTO saved;
  ELSE
    UPDATE public.customer_address a
       SET label = COALESCE(p_data ->> 'label', a.label), postal_code = app.clean_digits(p_data ->> 'postalCode'),
           street = app.clean_text(p_data ->> 'street'), street_number = app.clean_text(p_data ->> 'streetNumber'),
           complement = app.clean_text(p_data ->> 'complement'), district = app.clean_text(p_data ->> 'district'),
           city = app.clean_text(p_data ->> 'city'), city_code = app.clean_digits(p_data ->> 'cityCode'),
           state = pg_catalog.upper(app.clean_text(p_data ->> 'state')), reference = app.clean_text(p_data ->> 'reference'),
           is_primary = a.is_primary OR make_primary
     WHERE a.id = p_id AND a.customer_id = p_customer_id AND a.deleted_at IS NULL
    RETURNING id INTO saved;
    IF saved IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer_address %s.', p_id);
    END IF;
  END IF;
  -- Desmarcar o principal anterior antes de marcar o novo deixa o cadastro sem principal por um
  -- instante: o espelho final usa o que ficou.
  PERFORM app.customer_mirror_contacts(p_customer_id);
  RETURN saved;
END;
$$;

CREATE FUNCTION app.customer_phone_write(p_group_id uuid, p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  saved uuid;
  make_primary boolean;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.customer c WHERE c.id = p_customer_id AND c.economic_group_id = p_group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_customer_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'O telefone do cliente é inválido.' USING ERRCODE = 'FA677', DETAIL = 'Telefone fora do formato.';
  END IF;
  IF app.clean_digits(p_data ->> 'number') IS NULL THEN
    RAISE EXCEPTION 'O telefone do cliente é inválido.' USING ERRCODE = 'FA677', DETAIL = 'Telefone sem número.';
  END IF;
  make_primary := COALESCE((p_data ->> 'isPrimary')::boolean, false)
    OR NOT EXISTS (SELECT 1 FROM public.customer_phone p WHERE p.customer_id = p_customer_id AND p.deleted_at IS NULL AND p.id IS DISTINCT FROM p_id);
  IF make_primary THEN
    UPDATE public.customer_phone p SET is_primary = false
     WHERE p.customer_id = p_customer_id AND p.is_primary AND p.deleted_at IS NULL AND p.id IS DISTINCT FROM p_id;
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.customer_phone (economic_group_id, customer_id, label, number, whatsapp, is_primary)
    VALUES (p_group_id, p_customer_id, COALESCE(p_data ->> 'label', 'mobile'), app.clean_digits(p_data ->> 'number'),
            COALESCE((p_data ->> 'whatsapp')::boolean, false), make_primary)
    RETURNING id INTO saved;
  ELSE
    UPDATE public.customer_phone p
       SET label = COALESCE(p_data ->> 'label', p.label), number = app.clean_digits(p_data ->> 'number'),
           whatsapp = COALESCE((p_data ->> 'whatsapp')::boolean, p.whatsapp), is_primary = p.is_primary OR make_primary
     WHERE p.id = p_id AND p.customer_id = p_customer_id AND p.deleted_at IS NULL
    RETURNING id INTO saved;
    IF saved IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer_phone %s.', p_id);
    END IF;
  END IF;
  PERFORM app.customer_mirror_contacts(p_customer_id);
  RETURN saved;
END;
$$;

-- Tira o endereço ou telefone (exclusão lógica). Se era o principal, o mais antigo que sobrou passa a ser.
CREATE FUNCTION app.customer_contact_remove(p_group_id uuid, p_kind text, p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  owner uuid;
  was_primary boolean;
BEGIN
  IF p_kind = 'address' THEN
    SELECT a.customer_id, a.is_primary INTO owner, was_primary FROM public.customer_address a
     WHERE a.id = p_id AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL FOR UPDATE;
    UPDATE public.customer_address a SET deleted_at = pg_catalog.clock_timestamp(), is_primary = false WHERE a.id = p_id AND owner IS NOT NULL;
    IF owner IS NOT NULL AND was_primary THEN
      UPDATE public.customer_address a SET is_primary = true
       WHERE a.id = (SELECT x.id FROM public.customer_address x WHERE x.customer_id = owner AND x.deleted_at IS NULL ORDER BY x.created_at, x.id LIMIT 1);
    END IF;
  ELSIF p_kind = 'phone' THEN
    SELECT p.customer_id, p.is_primary INTO owner, was_primary FROM public.customer_phone p
     WHERE p.id = p_id AND p.economic_group_id = p_group_id AND p.deleted_at IS NULL FOR UPDATE;
    UPDATE public.customer_phone p SET deleted_at = pg_catalog.clock_timestamp(), is_primary = false WHERE p.id = p_id AND owner IS NOT NULL;
    IF owner IS NOT NULL AND was_primary THEN
      UPDATE public.customer_phone p SET is_primary = true
       WHERE p.id = (SELECT x.id FROM public.customer_phone x WHERE x.customer_id = owner AND x.deleted_at IS NULL ORDER BY x.created_at, x.id LIMIT 1);
    END IF;
  END IF;
  IF owner IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('%s %s.', p_kind, p_id);
  END IF;
  PERFORM app.customer_mirror_contacts(owner);
END;
$$;

-- Retaguarda (customers.manage).
CREATE FUNCTION app.save_customer_address(p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$ SELECT app.customer_address_write(app.require_customers_manage(), p_customer_id, p_id, p_data) $$;
CREATE FUNCTION app.save_customer_phone(p_customer_id uuid, p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$ SELECT app.customer_phone_write(app.require_customers_manage(), p_customer_id, p_id, p_data) $$;
CREATE FUNCTION app.remove_customer_contact(p_kind text, p_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$ SELECT app.customer_contact_remove(app.require_customers_manage(), p_kind, p_id) $$;

-- PDV (online, como o cadastro de cliente): o operador com pdv.customer_create inclui ou altera
-- endereço e telefone do cliente; devolve o cliente atualizado para o caixa guardar.
CREATE FUNCTION app.pdv_require_customer_editor(p_operator_id uuid) RETURNS uuid
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid;
BEGIN
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = terminal_row.branch_id;
  IF p_operator_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_account u
        WHERE u.id = p_operator_id AND u.economic_group_id = group_id AND u.deleted_at IS NULL AND u.is_active
     ) OR NOT app.user_has_permission(p_operator_id, 'pdv.customer_create', terminal_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Endereço/telefone de cliente no PDV sem pdv.customer_create.';
  END IF;
  RETURN group_id;
END;
$$;

CREATE FUNCTION app.pdv_save_customer_contact(p_operator_id uuid, p_customer_id uuid, p_kind text, p_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.pdv_require_customer_editor(p_operator_id);
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  IF p_kind = 'address' THEN
    PERFORM app.customer_address_write(group_id, p_customer_id, p_id, p_data);
  ELSIF p_kind = 'phone' THEN
    PERFORM app.customer_phone_write(group_id, p_customer_id, p_id, p_data);
  ELSE
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Tipo de contato do cliente.';
  END IF;
  -- O caixa passa a receber o cliente nas próximas sincronizações.
  INSERT INTO public.pdv_customer_cache (economic_group_id, terminal_id, customer_id)
  VALUES (group_id, terminal_row.id, p_customer_id)
  ON CONFLICT DO NOTHING;
  RETURN (SELECT d.data FROM app.pdv_customer_data(terminal_row.id, ARRAY[p_customer_id]) d);
END;
$$;

-- ===== Base de CEPs =====

-- CEP da base da rede (ou nada).
CREATE FUNCTION app.postal_code_find(p_postal_code text) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('postal_code', p.postal_code, 'street', p.street, 'district', p.district, 'city', p.city,
                                       'city_code', p.city_code, 'state', p.state)
    FROM public.postal_code p
   WHERE p.postal_code = app.clean_digits(p_postal_code) AND p.deleted_at IS NULL
$$;

-- Ruas da cidade pelo nome (cada palavra digitada precisa aparecer), as mais parecidas primeiro.
CREATE FUNCTION app.postal_code_search(p_city_code text, p_query text, p_limit integer DEFAULT 20) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'postal_code', x.postal_code, 'street', x.street, 'district', x.district, 'city', x.city, 'city_code', x.city_code,
           'state', x.state) ORDER BY x.rank DESC, x.street, x.postal_code), '[]'::jsonb)
    FROM (
      SELECT p.*, ext.similarity(p.street_search, app.normalize_search(p_query)) AS rank
        FROM public.postal_code p
       WHERE p.deleted_at IS NULL AND p.city_code = p_city_code AND p.street IS NOT NULL
         AND pg_catalog.length(pg_catalog.btrim(COALESCE(p_query, ''))) >= 3
         AND p.street_search LIKE ALL (app.search_patterns(app.normalize_search(p_query)))
       ORDER BY rank DESC, p.street, p.postal_code
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 50))
    ) x
$$;

-- A API guarda o que o ViaCEP respondeu (só a rotina de CEP, app.worker = 'postal').
CREATE FUNCTION app.postal_code_save(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'postal' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Base de CEPs fora da rotina.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'A consulta de CEP devolveu dados inconsistentes.' USING ERRCODE = 'FA678', DETAIL = 'CEP fora do formato.';
  END IF;
  INSERT INTO public.postal_code (postal_code, street, district, city, city_code, state, source)
  VALUES (app.clean_digits(p_data ->> 'postal_code'), app.clean_text(p_data ->> 'street'), app.clean_text(p_data ->> 'district'),
          app.clean_text(p_data ->> 'city'), app.clean_digits(p_data ->> 'city_code'), pg_catalog.upper(app.clean_text(p_data ->> 'state')),
          'viacep')
  ON CONFLICT (postal_code) WHERE deleted_at IS NULL DO UPDATE
     SET street = EXCLUDED.street, district = EXCLUDED.district, city = EXCLUDED.city, city_code = EXCLUDED.city_code,
         state = EXCLUDED.state, source = 'viacep';
END;
$$;

-- Endereço cadastrado (cliente, filial, fornecedor) com CEP que a base não tem: entra na base.
CREATE FUNCTION app.postal_code_learn() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.postal_code ~ '^[0-9]{8}$' AND NULLIF(pg_catalog.btrim(NEW.city), '') IS NOT NULL AND NEW.state ~ '^[A-Z]{2}$'
     AND pg_catalog.length(pg_catalog.btrim(NEW.city)) <= 100 AND COALESCE(pg_catalog.length(pg_catalog.btrim(NEW.street)), 0) <= 150
     AND COALESCE(pg_catalog.length(pg_catalog.btrim(NEW.district)), 0) <= 100 THEN
    INSERT INTO public.postal_code (postal_code, street, district, city, city_code, state, source)
    VALUES (NEW.postal_code, NULLIF(pg_catalog.btrim(NEW.street), ''), NULLIF(pg_catalog.btrim(NEW.district), ''),
            pg_catalog.btrim(NEW.city), NEW.city_code, NEW.state, 'register')
    ON CONFLICT (postal_code) WHERE deleted_at IS NULL DO NOTHING;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER postal_code_learn AFTER INSERT OR UPDATE OF postal_code ON customer_address
  FOR EACH ROW EXECUTE FUNCTION app.postal_code_learn();
CREATE TRIGGER postal_code_learn AFTER INSERT OR UPDATE OF postal_code ON branch
  FOR EACH ROW EXECUTE FUNCTION app.postal_code_learn();
CREATE TRIGGER postal_code_learn AFTER INSERT OR UPDATE OF postal_code ON supplier
  FOR EACH ROW EXECUTE FUNCTION app.postal_code_learn();

-- O cadastro do cliente pela retaguarda só mexe no endereço e telefone quando eles vêm no pedido
-- (a tela nova grava endereços e telefones à parte).

CREATE OR REPLACE FUNCTION app.update_customer(p_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_customers_manage();
BEGIN
  UPDATE public.customer c
     SET document = COALESCE(app.clean_document(p_data ->> 'document'), ''),
         name = COALESCE(app.clean_text(p_data ->> 'name'), ''),
         trade_name = app.clean_text(p_data ->> 'tradeName'),
         birth_date = (p_data ->> 'birthDate')::date,
         phone = CASE WHEN p_data ? 'phone' THEN app.clean_digits(p_data ->> 'phone') ELSE c.phone END,
         email = pg_catalog.lower(app.clean_text(p_data ->> 'email')),
         postal_code = CASE WHEN p_data ? 'postalCode' THEN app.clean_digits(p_data ->> 'postalCode') ELSE c.postal_code END,
         street = CASE WHEN p_data ? 'street' THEN app.clean_text(p_data ->> 'street') ELSE c.street END,
         street_number = CASE WHEN p_data ? 'streetNumber' THEN app.clean_text(p_data ->> 'streetNumber') ELSE c.street_number END,
         complement = CASE WHEN p_data ? 'complement' THEN app.clean_text(p_data ->> 'complement') ELSE c.complement END,
         district = CASE WHEN p_data ? 'district' THEN app.clean_text(p_data ->> 'district') ELSE c.district END,
         city = CASE WHEN p_data ? 'city' THEN app.clean_text(p_data ->> 'city') ELSE c.city END,
         city_code = CASE WHEN p_data ? 'cityCode' THEN app.clean_digits(p_data ->> 'cityCode') ELSE c.city_code END,
         state = CASE WHEN p_data ? 'state' THEN pg_catalog.upper(app.clean_text(p_data ->> 'state')) ELSE c.state END,
         state_registration = app.clean_state_registration(p_data ->> 'stateRegistration'),
         ie_indicator = app.clean_ie_indicator(p_data ->> 'ieIndicator')
   WHERE c.id = p_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('customer %s.', p_id);
  END IF;
END;
$$;

-- O caixa recebe os endereços e telefones do cliente.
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


REVOKE ALL ON FUNCTION app.customer_mirror_contacts(uuid), app.customer_address_write(uuid, uuid, uuid, jsonb),
  app.customer_phone_write(uuid, uuid, uuid, jsonb), app.customer_contact_remove(uuid, text, uuid), app.pdv_require_customer_editor(uuid)
  FROM PUBLIC;
REVOKE ALL ON FUNCTION app.customer_contacts(uuid), app.save_customer_address(uuid, uuid, jsonb), app.save_customer_phone(uuid, uuid, jsonb),
  app.remove_customer_contact(text, uuid), app.pdv_save_customer_contact(uuid, uuid, text, uuid, jsonb), app.postal_code_find(text),
  app.postal_code_search(text, text, integer), app.postal_code_save(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.customer_contacts(uuid), app.save_customer_address(uuid, uuid, jsonb), app.save_customer_phone(uuid, uuid, jsonb),
  app.remove_customer_contact(text, uuid), app.pdv_save_customer_contact(uuid, uuid, text, uuid, jsonb), app.postal_code_find(text),
  app.postal_code_search(text, text, integer), app.postal_code_save(jsonb) TO farmaerp_app;
