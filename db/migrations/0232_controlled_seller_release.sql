-- Up Migration

-- Receita do controlado sem PIN do farmacêutico (pedido de 08/12).
-- O PDV só pede o farmacêutico quando falta algum dado obrigatório da receita; aí a venda sobe
-- pendente (dados do SNGPC pendentes), agora podendo levar o lote. Receita completa fica no nome do
-- vendedor, e a central deixa de alertar "liberado por quem não é farmacêutico" nesse caso.

CREATE OR REPLACE FUNCTION app.record_controlled_dispensing(
  p_terminal public.terminal, p_group_id uuid, p_sale_id uuid, p_item_id uuid, p_product public.product, p_item jsonb,
  p_sold_at timestamptz
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  data jsonb := p_item -> 'controlled';
  product_class text;
  expected_type text;
  pharmacist uuid := (data ->> 'pharmacist_id')::uuid;
  sold_day date := (p_sold_at AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  SELECT cp.controlled_class INTO product_class FROM public.catalog_product cp WHERE cp.id = p_product.catalog_product_id;
  IF product_class IS NULL THEN
    RAISE EXCEPTION 'Os dados do controlado vendido estão incompletos ou inválidos.'
      USING ERRCODE = 'FA990', DETAIL = 'Dados de controlado em produto que não é controlado.';
  END IF;
  BEGIN
    INSERT INTO public.controlled_dispensing (
      id, economic_group_id, branch_id, sale_id, sale_item_id, product_id, batch_id, quantity, controlled_class, status,
      pharmacist_id, pending_reason, prescription_type, prescription_number, prescription_date, prescriber_name,
      prescriber_council, prescriber_number, prescriber_state, buyer_name, buyer_document_type, buyer_document,
      buyer_issuer, buyer_state, patient_name, patient_age, patient_sex
    ) VALUES (
      (data ->> 'id')::uuid, p_group_id, p_terminal.branch_id, p_sale_id, p_item_id, p_product.id,
      (p_item ->> 'batch_id')::uuid, (p_item ->> 'quantity')::numeric, product_class, data ->> 'status', pharmacist,
      NULLIF(pg_catalog.btrim(data ->> 'pending_reason'), ''), data ->> 'prescription_type',
      NULLIF(pg_catalog.btrim(data ->> 'prescription_number'), ''), (data ->> 'prescription_date')::date,
      NULLIF(pg_catalog.btrim(data ->> 'prescriber_name'), ''), data ->> 'prescriber_council',
      NULLIF(pg_catalog.btrim(data ->> 'prescriber_number'), ''), data ->> 'prescriber_state',
      NULLIF(pg_catalog.btrim(data ->> 'buyer_name'), ''), data ->> 'buyer_document_type',
      NULLIF(pg_catalog.btrim(data ->> 'buyer_document'), ''), NULLIF(pg_catalog.btrim(data ->> 'buyer_issuer'), ''),
      data ->> 'buyer_state', NULLIF(pg_catalog.btrim(data ->> 'patient_name'), ''), (data ->> 'patient_age')::smallint,
      data ->> 'patient_sex'
    );
  EXCEPTION
    WHEN check_violation OR not_null_violation OR invalid_text_representation OR datetime_field_overflow
         OR invalid_datetime_format OR numeric_value_out_of_range OR string_data_right_truncation OR unique_violation THEN
      RAISE EXCEPTION 'Os dados do controlado vendido estão incompletos ou inválidos.'
        USING ERRCODE = 'FA990', DETAIL = pg_catalog.format('Controlado do item %s: %s.', p_item_id, SQLERRM);
  END;

  -- Receita completa fica no nome de quem vendeu (vendedor ou balconista do orçamento): alerta só se
  -- não tem nem venda nem orçamento nem dispensação. Pendente (receita incompleta) só o farmacêutico libera.
  IF NOT app.user_has_permission(pharmacist, 'controlled.dispense', p_terminal.branch_id)
     AND (data ->> 'status' = 'pending'
          OR NOT (app.user_has_permission(pharmacist, 'sales.sell', p_terminal.branch_id)
                  OR app.user_has_permission(pharmacist, 'sales.quote', p_terminal.branch_id))) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, p_sale_id, p_item_id, 'controlled_release',
            pg_catalog.jsonb_build_object('pharmacist_id', pharmacist));
  END IF;
  IF data ->> 'status' = 'pending' THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, p_sale_id, p_item_id, 'controlled_pending',
            pg_catalog.jsonb_build_object('reason', NULLIF(pg_catalog.btrim(data ->> 'pending_reason'), '')));
    RETURN;
  END IF;
  expected_type := app.prescription_type_for(product_class);
  IF data ->> 'prescription_type' <> expected_type THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, p_sale_id, p_item_id, 'prescription_type',
            pg_catalog.jsonb_build_object('class', product_class, 'expected', expected_type, 'received', data ->> 'prescription_type'));
  END IF;
  IF (data ->> 'prescription_date')::date > sold_day
     OR (data ->> 'prescription_date')::date + app.prescription_valid_days(data ->> 'prescription_type') < sold_day THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, p_sale_id, p_item_id, 'prescription_expired',
            pg_catalog.jsonb_build_object('prescription_date', data ->> 'prescription_date', 'sold_on', sold_day,
                                          'valid_days', app.prescription_valid_days(data ->> 'prescription_type')));
  END IF;
END;
$$;
