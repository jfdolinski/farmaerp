-- Up Migration

-- Médicos do cliente também pela manutenção do SNGPC (pedido de 08/12).
-- A venda que saiu pendente e teve a receita completada na manutenção liga o cliente da venda ao
-- prescritor do complemento, como a receita completa do caixa. A correção (complemento antigo
-- desativado, outro no lugar) tira a receita antiga da ligação antes de somar a nova. O prescritor
-- cadastrado depois também liga as receitas completadas na manutenção.

-- Tira uma receita da ligação; a última apaga a ligação (exclusão lógica).
CREATE FUNCTION app.unlink_customer_professional(p_customer_id uuid, p_professional_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  link public.customer_professional;
BEGIN
  SELECT * INTO link FROM public.customer_professional
   WHERE customer_id = p_customer_id AND health_professional_id = p_professional_id AND deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  IF link.prescriptions > 1 THEN
    UPDATE public.customer_professional SET prescriptions = prescriptions - 1, updated_at = pg_catalog.now() WHERE id = link.id;
  ELSE
    UPDATE public.customer_professional SET deleted_at = pg_catalog.now() WHERE id = link.id;
  END IF;
  PERFORM app.mark_sync_change('customer', p_customer_id, link.economic_group_id, NULL);
END;
$$;

-- Complemento novo liga; complemento desativado (correção) desliga.
CREATE FUNCTION app.sngpc_complement_link() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  row public.sngpc_dispensing_complement := CASE WHEN TG_OP = 'INSERT' THEN NEW ELSE OLD END;
  customer uuid;
  sold timestamptz;
  professional uuid;
BEGIN
  IF TG_OP = 'INSERT' AND NEW.deleted_at IS NOT NULL THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'UPDATE' AND NOT (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL) THEN
    RETURN NULL;
  END IF;
  SELECT s.customer_id, s.sold_at INTO customer, sold
    FROM public.controlled_dispensing d JOIN public.sale s ON s.id = d.sale_id
   WHERE d.id = row.dispensing_id;
  professional := app.professional_for_prescription(row.economic_group_id, row.prescriber_council, row.prescriber_number, row.prescriber_state);
  IF customer IS NULL OR professional IS NULL THEN
    RETURN NULL;
  END IF;
  IF TG_OP = 'INSERT' THEN
    PERFORM app.link_customer_professional(row.economic_group_id, customer, professional, COALESCE(sold, row.created_at));
  ELSE
    PERFORM app.unlink_customer_professional(customer, professional);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER sngpc_complement_link AFTER INSERT OR UPDATE ON sngpc_dispensing_complement
  FOR EACH ROW EXECUTE FUNCTION app.sngpc_complement_link();

-- Prescritor cadastrado depois: liga as receitas do caixa e as completadas na manutenção.
CREATE OR REPLACE FUNCTION app.health_professional_link() RETURNS trigger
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
    SELECT rx.customer_id, pg_catalog.min(rx.sold_at) AS first_at, pg_catalog.max(rx.sold_at) AS last_at, pg_catalog.count(*)::integer AS total
      FROM (
        SELECT s.customer_id, s.sold_at, d.prescriber_council AS council, d.prescriber_number AS number, d.prescriber_state AS state
          FROM public.controlled_dispensing d
          JOIN public.sale s ON s.id = d.sale_id
         WHERE d.economic_group_id = NEW.economic_group_id AND d.deleted_at IS NULL AND d.status = 'complete'
        UNION ALL
        SELECT s.customer_id, s.sold_at, c.prescriber_council, c.prescriber_number, c.prescriber_state
          FROM public.sngpc_dispensing_complement c
          JOIN public.controlled_dispensing d ON d.id = c.dispensing_id
          JOIN public.sale s ON s.id = d.sale_id
         WHERE c.economic_group_id = NEW.economic_group_id AND c.deleted_at IS NULL
      ) rx
     WHERE rx.customer_id IS NOT NULL
       AND rx.council = NEW.council AND rx.state = NEW.state
       AND pg_catalog.upper(pg_catalog.ltrim(rx.number, '0')) = pg_catalog.upper(pg_catalog.ltrim(NEW.registration, '0'))
       AND NOT EXISTS (SELECT 1 FROM public.customer_professional cp
                        WHERE cp.customer_id = rx.customer_id AND cp.health_professional_id = NEW.id AND cp.deleted_at IS NULL)
     GROUP BY rx.customer_id
  LOOP
    PERFORM app.link_customer_professional(NEW.economic_group_id, pair.customer_id, NEW.id, pair.last_at, pair.total, pair.first_at);
  END LOOP;
  RETURN NULL;
END;
$$;

-- Carga dos complementos que já existem.
DO $$
DECLARE
  pair record;
BEGIN
  FOR pair IN
    SELECT c.economic_group_id, s.customer_id, hp.id AS professional_id,
           min(s.sold_at) AS first_at, max(s.sold_at) AS last_at, count(*)::integer AS total
      FROM sngpc_dispensing_complement c
      JOIN controlled_dispensing d ON d.id = c.dispensing_id
      JOIN sale s ON s.id = d.sale_id
      JOIN health_professional hp ON hp.economic_group_id = c.economic_group_id AND hp.deleted_at IS NULL
       AND hp.council = c.prescriber_council AND hp.state = c.prescriber_state
       AND upper(ltrim(hp.registration, '0')) = upper(ltrim(c.prescriber_number, '0'))
     WHERE c.deleted_at IS NULL AND s.customer_id IS NOT NULL
     GROUP BY c.economic_group_id, s.customer_id, hp.id
  LOOP
    PERFORM app.link_customer_professional(pair.economic_group_id, pair.customer_id, pair.professional_id, pair.last_at, pair.total, pair.first_at);
  END LOOP;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
