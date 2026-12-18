-- Up Migration

-- Status próprio da rede, na mesma lógica do preço da rede (pedido de 17/12). A rede tem um status
-- padrão; a filial sem status próprio segue a rede; a filial com status próprio é exceção e pode voltar
-- a seguir a rede.
--
-- product_branch_status.status continua sendo o status EM VIGOR da filial (o próprio, senão o da rede):
-- vendas, estoque, buscas, views e a descida para o PDV seguem lendo a mesma coluna, sem mudança. O que
-- muda é quem escreve nela: mudar o status da rede atualiza junto as filiais que seguem a rede, na mesma
-- transação (e a descida para o PDV é marcada pela trigger de sincronização de cada linha).
--
-- Dados existentes: a rede nasce ativa; filial ativa passa a seguir a rede (o efeito é o mesmo) e
-- filial com outro status fica com ele como status próprio. Nada muda na venda.

CREATE TABLE product_network_status (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  product_id uuid NOT NULL REFERENCES product (id),
  status text NOT NULL DEFAULT 'active' CONSTRAINT product_network_status_status_check CHECK (
    status IN ('active', 'on_order', 'blocked', 'inactive')
  ),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX product_network_status_product_active_key
  ON product_network_status (product_id) WHERE deleted_at IS NULL;

CALL app.apply_table_standard('public.product_network_status');

CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_network_status
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'product_id');

-- Verdadeiro: a filial segue o status da rede. Falso: status próprio (exceção).
ALTER TABLE product_branch_status ADD COLUMN follows_network boolean NOT NULL DEFAULT true;

-- Histórico: a mudança da rede não tem filial; a da filial diz se ela passou a seguir a rede.
ALTER TABLE product_status_event
  ALTER COLUMN product_branch_status_id DROP NOT NULL,
  ALTER COLUMN branch_id DROP NOT NULL,
  ADD COLUMN product_network_status_id uuid REFERENCES product_network_status (id),
  ADD COLUMN follows_network boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT product_status_event_target_check CHECK (
    (product_branch_status_id IS NOT NULL AND branch_id IS NOT NULL AND product_network_status_id IS NULL)
    OR (product_branch_status_id IS NULL AND branch_id IS NULL AND product_network_status_id IS NOT NULL
        AND NOT follows_network)
  );
CREATE INDEX product_status_event_network_idx ON product_status_event (product_network_status_id, created_at DESC);

DROP TRIGGER block_immutable_columns ON product_status_event;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_status_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'product_branch_status_id', 'product_network_status_id', 'economic_group_id', 'branch_id', 'old_status',
    'new_status', 'reason', 'follows_network'
  );

-- Produtos que já existem: rede ativa; filial com status diferente de ativo fica como exceção.
INSERT INTO product_network_status (economic_group_id, product_id)
SELECT p.economic_group_id, p.id FROM product p WHERE p.deleted_at IS NULL;

UPDATE product_branch_status SET follows_network = false
 WHERE deleted_at IS NULL AND status <> 'active';

-- Produto novo: rede ativa e uma linha por filial, seguindo a rede.
CREATE OR REPLACE FUNCTION app.create_status_for_product() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.product_network_status (economic_group_id, product_id)
  VALUES (NEW.economic_group_id, NEW.id);
  INSERT INTO public.product_branch_status (economic_group_id, product_id, branch_id)
  SELECT NEW.economic_group_id, NEW.id, b.id
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE c.economic_group_id = NEW.economic_group_id AND b.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

-- Filial nova: segue o status da rede de cada produto (não nasce ativa num produto bloqueado na rede).
CREATE OR REPLACE FUNCTION app.create_status_for_branch() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  INSERT INTO public.product_branch_status (economic_group_id, product_id, branch_id, status)
  SELECT p.economic_group_id, p.id, NEW.id, COALESCE(n.status, 'active')
    FROM public.product p
    JOIN public.company c ON c.economic_group_id = p.economic_group_id
    LEFT JOIN public.product_network_status n ON n.product_id = p.id AND n.deleted_at IS NULL
   WHERE c.id = NEW.company_id AND p.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

-- Muda o status da rede e/ou de várias filiais de uma vez: ou tudo, ou nada. Status vazio numa filial
-- = voltar a seguir a rede. A rede vem primeiro (a filial que volta a seguir a rede pega o status novo
-- dela) e as filiais seguem a ordem fixa das travas, que evita bloqueio mútuo entre ações em massa.
-- Sair de "inativo" (na rede ou na filial, inclusive voltando a seguir uma rede que não está inativa)
-- só pela reativação, que pede a senha.
DROP FUNCTION app.set_product_status(uuid, uuid[], text, text);
DROP FUNCTION app.reactivate_product(uuid, uuid[], text, text);
DROP FUNCTION app.apply_product_status(uuid, uuid[], text, text, text, boolean);

CREATE FUNCTION app.apply_product_status(
  p_product_id uuid, p_network boolean, p_branch_ids uuid[], p_status text, p_reason text, p_code text,
  p_reactivating boolean
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product := app.lock_product(p_product_id);
  network_row public.product_network_status;
  requested uuid;
  current_row public.product_branch_status;
  new_status text;
BEGIN
  IF pg_catalog.btrim(COALESCE(p_reason, '')) = '' THEN
    RAISE EXCEPTION 'Informe o motivo desta ação.'
      USING ERRCODE = 'FA302', DETAIL = 'Mudança de status sem motivo.';
  END IF;
  IF NOT COALESCE(p_network, false) AND COALESCE(pg_catalog.cardinality(p_branch_ids), 0) = 0 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Mudança de status sem rede nem filial.';
  END IF;
  IF COALESCE(p_network, false) AND p_status IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'A rede não segue outro status.';
  END IF;
  IF p_reactivating AND p_status = 'inactive' THEN
    RAISE EXCEPTION 'O status informado é inválido.'
      USING ERRCODE = 'FA615', DETAIL = 'Reativação para inativo.';
  END IF;

  SELECT * INTO network_row FROM public.product_network_status n
   WHERE n.product_id = target.id AND n.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Status da rede do produto %s.', target.id);
  END IF;

  IF COALESCE(p_network, false) THEN
    -- Como no preço da rede: a permissão precisa valer em todas as filiais.
    IF NOT app.has_permission(p_code) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.'
        USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('%s na rede.', p_code);
    END IF;
    IF p_reactivating AND network_row.status <> 'inactive' THEN
      RAISE EXCEPTION 'Só produto inativo pode ser reativado.'
        USING ERRCODE = 'FA616', DETAIL = pg_catalog.format('A rede está em %s.', network_row.status);
    END IF;
    IF NOT p_reactivating AND network_row.status = 'inactive' AND p_status <> 'inactive' THEN
      RAISE EXCEPTION 'Este produto está inativo na rede.'
        USING ERRCODE = 'FA359', DETAIL = pg_catalog.format('Produto %s.', target.id);
    END IF;

    IF network_row.status <> p_status THEN
      UPDATE public.product_network_status n SET status = p_status WHERE n.id = network_row.id;
      INSERT INTO public.product_status_event (
        product_network_status_id, economic_group_id, old_status, new_status, reason
      ) VALUES (
        network_row.id, network_row.economic_group_id, network_row.status, p_status, pg_catalog.btrim(p_reason)
      );
      -- As filiais que seguem a rede mudam junto (o histórico fica na linha da rede).
      PERFORM 1 FROM public.product_branch_status s
        WHERE s.product_id = target.id AND s.follows_network AND s.deleted_at IS NULL
        ORDER BY s.branch_id
        FOR UPDATE;
      UPDATE public.product_branch_status s SET status = p_status
       WHERE s.product_id = target.id AND s.follows_network AND s.deleted_at IS NULL AND s.status <> p_status;
      network_row.status := p_status;
    END IF;
  END IF;

  FOR requested IN
    SELECT DISTINCT value FROM pg_catalog.unnest(COALESCE(p_branch_ids, '{}')) AS value ORDER BY value
  LOOP
    SELECT * INTO current_row FROM public.product_branch_status s
     WHERE s.product_id = target.id AND s.branch_id = requested AND s.deleted_at IS NULL
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Status do produto %s na filial %s.', target.id, requested);
    END IF;
    IF NOT app.has_permission(p_code, requested) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.'
        USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('%s na filial %s.', p_code, requested);
    END IF;

    -- Rede marcada na mesma ação: quem segue a rede já mudou junto com ela e continua seguindo
    -- (marcar a rede e todas as filiais não prende o status de cada uma).
    CONTINUE WHEN COALESCE(p_network, false) AND current_row.follows_network;

    new_status := COALESCE(p_status, network_row.status);
    IF p_reactivating AND current_row.status <> 'inactive' THEN
      RAISE EXCEPTION 'Só produto inativo pode ser reativado.'
        USING ERRCODE = 'FA616', DETAIL = pg_catalog.format('Filial %s está em %s.', requested, current_row.status);
    END IF;
    IF p_reactivating AND new_status = 'inactive' THEN
      RAISE EXCEPTION 'O status informado é inválido.'
        USING ERRCODE = 'FA615', DETAIL = pg_catalog.format('Filial %s voltaria a seguir a rede inativa.', requested);
    END IF;
    IF NOT p_reactivating AND current_row.status = 'inactive' AND new_status <> 'inactive' THEN
      RAISE EXCEPTION 'Este produto está inativo nesta filial.'
        USING ERRCODE = 'FA611', DETAIL = pg_catalog.format('Filial %s.', requested);
    END IF;

    -- Nada muda: não há o que registrar.
    CONTINUE WHEN p_status IS NULL AND current_row.follows_network;
    CONTINUE WHEN p_status IS NOT NULL AND NOT current_row.follows_network AND current_row.status = p_status;

    UPDATE public.product_branch_status s
       SET status = new_status, follows_network = (p_status IS NULL)
     WHERE s.id = current_row.id;
    INSERT INTO public.product_status_event (
      product_branch_status_id, economic_group_id, branch_id, old_status, new_status, reason, follows_network
    ) VALUES (
      current_row.id, current_row.economic_group_id, requested, current_row.status, new_status,
      pg_catalog.btrim(p_reason), p_status IS NULL
    );
  END LOOP;
END;
$$;

-- Rede (p_network) e/ou filiais. Status vazio nas filiais: voltam a seguir a rede.
CREATE FUNCTION app.set_product_status(
  p_product_id uuid, p_network boolean, p_branch_ids uuid[], p_status text, p_reason text
) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.apply_product_status(p_product_id, p_network, p_branch_ids, p_status, p_reason, 'products.status', false)
$$;

-- Só filiais (forma anterior, mantida para quem já chama assim).
CREATE FUNCTION app.set_product_status(p_product_id uuid, p_branch_ids uuid[], p_status text, p_reason text) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.apply_product_status(p_product_id, false, p_branch_ids, p_status, p_reason, 'products.status', false)
$$;

-- A senha é conferida pela API, que guarda o Argon2, antes de chamar estas funções.
CREATE FUNCTION app.reactivate_product(
  p_product_id uuid, p_network boolean, p_branch_ids uuid[], p_status text, p_reason text
) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.apply_product_status(p_product_id, p_network, p_branch_ids, p_status, p_reason, 'products.reactivate', true)
$$;

CREATE FUNCTION app.reactivate_product(p_product_id uuid, p_branch_ids uuid[], p_status text, p_reason text) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.apply_product_status(p_product_id, false, p_branch_ids, p_status, p_reason, 'products.reactivate', true)
$$;

-- Grade do cadastro: agora diz se a filial segue o status da rede.
DROP FUNCTION app.product_branch_grid(uuid);
CREATE FUNCTION app.product_branch_grid(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, state text, pmc_region text, status text,
  exception_price numeric, effective_price numeric, pmc numeric, above_pmc boolean, factory_price numeric,
  follows_network boolean
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT computed.branch_id, computed.name, computed.state, computed.pmc_region, computed.status,
         computed.exception_price, computed.effective_price, computed.pmc,
         COALESCE(computed.uses_pmc AND computed.effective_price > computed.pmc, false),
         computed.factory_price, computed.follows_network
    FROM (
      SELECT s.branch_id, b.name, b.state::text AS state, b.pmc_region, s.status, s.follows_network, p.uses_pmc,
             (SELECT pp.price FROM public.product_price pp
               WHERE pp.product_id = p.id AND pp.branch_id = s.branch_id AND pp.deleted_at IS NULL
               ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1) AS exception_price,
             app.effective_price(p.id, s.branch_id) AS effective_price,
             app.effective_pmc(p.id, b.state, b.pmc_region) AS pmc,
             app.effective_factory_price(p.id, b.state, b.pmc_region) AS factory_price
        FROM public.product_branch_status s
        JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL
        JOIN public.branch b ON b.id = s.branch_id AND b.deleted_at IS NULL
       WHERE s.product_id = p_product_id AND s.deleted_at IS NULL
    ) AS computed
   ORDER BY computed.name
$$;

-- O histórico da rede não tem filial: aparece para quem vê produtos.
DROP POLICY product_status_event_select ON product_status_event;
CREATE POLICY product_status_event_select ON product_status_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('products.view')
                  OR app.has_permission_anywhere('products.manage'))
         AND (branch_id IS NULL OR branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])));
CREATE POLICY product_network_status_select ON product_network_status FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (SELECT app.has_permission_anywhere('products.view')
                  OR app.has_permission_anywhere('products.manage')));
GRANT SELECT ON product_network_status TO farmaerp_app;

-- security_invoker precisa ser repetido: CREATE OR REPLACE substitui as opções da view.
CREATE OR REPLACE VIEW v_product_branch_status WITH (security_invoker = true) AS
  SELECT * FROM product_branch_status WHERE deleted_at IS NULL;
CREATE OR REPLACE VIEW v_product_status_event WITH (security_invoker = true) AS
  SELECT * FROM product_status_event WHERE deleted_at IS NULL;
CREATE VIEW v_product_network_status WITH (security_invoker = true) AS
  SELECT * FROM product_network_status WHERE deleted_at IS NULL;
GRANT SELECT ON v_product_network_status TO farmaerp_app;

REVOKE ALL ON FUNCTION
  app.apply_product_status(uuid, boolean, uuid[], text, text, text, boolean),
  app.set_product_status(uuid, boolean, uuid[], text, text),
  app.set_product_status(uuid, uuid[], text, text),
  app.reactivate_product(uuid, boolean, uuid[], text, text),
  app.reactivate_product(uuid, uuid[], text, text),
  app.product_branch_grid(uuid)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_product_status(uuid, boolean, uuid[], text, text),
  app.set_product_status(uuid, uuid[], text, text),
  app.reactivate_product(uuid, boolean, uuid[], text, text),
  app.reactivate_product(uuid, uuid[], text, text),
  app.product_branch_grid(uuid)
TO farmaerp_app;
