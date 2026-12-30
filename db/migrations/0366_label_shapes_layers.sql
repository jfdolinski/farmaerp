-- Up Migration

-- Etiquetas, 3ª entrega das ferramentas de edição (pedido de 29/12/2026): formas (círculo, estrela, selo, faixa e
-- balão), linha tracejada, letras de cartaz, sublinhado, maiúsculas, contorno, espaço entre letras e linhas,
-- transparência, imagem que preenche a caixa, grupos e camadas (nome, travar, esconder). Modelo antigo continua igual.

CREATE OR REPLACE FUNCTION app.label_element(p_element jsonb, p_width numeric, p_height numeric, p_group_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_type text := p_element ->> 'type';
  v_key text;
  v_result jsonb;
BEGIN
  IF pg_catalog.jsonb_typeof(p_element) IS DISTINCT FROM 'object'
     OR v_type IS NULL OR v_type NOT IN ('text', 'field', 'image', 'barcode', 'line', 'rect', 'qr', 'shape') THEN
    RETURN NULL;
  END IF;
  FOREACH v_key IN ARRAY ARRAY['x', 'y', 'w', 'h'] LOOP
    IF pg_catalog.jsonb_typeof(p_element -> v_key) IS DISTINCT FROM 'number' THEN
      RETURN NULL;
    END IF;
  END LOOP;
  IF (p_element ->> 'x')::numeric < 0 OR (p_element ->> 'y')::numeric < 0
     OR (p_element ->> 'w')::numeric < 0.1 OR (p_element ->> 'h')::numeric < 0.1
     OR (p_element ->> 'x')::numeric + (p_element ->> 'w')::numeric > p_width + 0.05
     OR (p_element ->> 'y')::numeric + (p_element ->> 'h')::numeric > p_height + 0.05 THEN
    RETURN NULL;
  END IF;
  v_result := pg_catalog.jsonb_build_object(
    'type', v_type,
    'x', pg_catalog.round((p_element ->> 'x')::numeric, 2), 'y', pg_catalog.round((p_element ->> 'y')::numeric, 2),
    'w', pg_catalog.round((p_element ->> 'w')::numeric, 2), 'h', pg_catalog.round((p_element ->> 'h')::numeric, 2));
  -- Só entra no resultado o que foi pedido: modelo antigo continua igual.
  IF (p_element ? 'turn' AND (pg_catalog.jsonb_typeof(p_element -> 'turn') <> 'number'
                              OR (p_element ->> 'turn')::numeric NOT IN (0, 90, 180, 270)))
     OR (p_element ? 'tilt' AND (pg_catalog.jsonb_typeof(p_element -> 'tilt') <> 'number'
                                 OR (p_element ->> 'tilt')::numeric NOT BETWEEN -45 AND 45))
     OR (p_element ? 'showWhen' AND COALESCE(p_element ->> 'showWhen', '') NOT IN ('always', 'discount', 'no_discount', 'quantity', 'take_pay'))
     OR (p_element ? 'opacity' AND (pg_catalog.jsonb_typeof(p_element -> 'opacity') <> 'number'
                                    OR (p_element ->> 'opacity')::numeric NOT BETWEEN 0.1 AND 1))
     OR (p_element ? 'name' AND (pg_catalog.jsonb_typeof(p_element -> 'name') <> 'string' OR pg_catalog.length(p_element ->> 'name') > 40))
     OR (p_element ? 'locked' AND pg_catalog.jsonb_typeof(p_element -> 'locked') <> 'boolean')
     OR (p_element ? 'hidden' AND pg_catalog.jsonb_typeof(p_element -> 'hidden') <> 'boolean')
     OR (p_element ? 'group' AND (pg_catalog.jsonb_typeof(p_element -> 'group') <> 'number'
                                  OR (p_element ->> 'group')::numeric NOT BETWEEN 1 AND 999
                                  OR (p_element ->> 'group')::numeric <> pg_catalog.trunc((p_element ->> 'group')::numeric))) THEN
    RETURN NULL;
  END IF;
  v_result := v_result || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'turn', NULLIF((p_element ->> 'turn')::numeric::integer, 0),
    'tilt', NULLIF(pg_catalog.round((p_element ->> 'tilt')::numeric, 1), 0),
    'showWhen', NULLIF(p_element ->> 'showWhen', 'always'),
    -- Código apagado não é lido: transparência só nos outros.
    'opacity', CASE WHEN v_type NOT IN ('barcode', 'qr') THEN NULLIF(pg_catalog.round((p_element ->> 'opacity')::numeric, 2), 1) END,
    'name', NULLIF(pg_catalog.btrim(p_element ->> 'name'), ''),
    'locked', NULLIF((p_element ->> 'locked')::boolean, false),
    'hidden', NULLIF((p_element ->> 'hidden')::boolean, false),
    'group', (p_element ->> 'group')::numeric::integer));
  IF v_type IN ('text', 'field', 'line', 'rect', 'shape') THEN
    FOREACH v_key IN ARRAY ARRAY['color', 'background', 'outlineColor'] LOOP
      IF p_element ? v_key AND (pg_catalog.jsonb_typeof(p_element -> v_key) <> 'string'
                                OR (p_element ->> v_key) !~ '^#[0-9a-f]{6}$') THEN
        RETURN NULL;
      END IF;
    END LOOP;
    IF p_element ? 'radius' AND (pg_catalog.jsonb_typeof(p_element -> 'radius') <> 'number'
                                 OR (p_element ->> 'radius')::numeric NOT BETWEEN 0 AND 100) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('color', p_element ->> 'color'));
    IF v_type <> 'line' THEN
      v_result := v_result || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'background', p_element ->> 'background', 'radius', NULLIF(pg_catalog.round((p_element ->> 'radius')::numeric, 1), 0)));
    END IF;
  END IF;
  IF v_type IN ('text', 'field') THEN
    IF (p_element ? 'fontSize' AND (pg_catalog.jsonb_typeof(p_element -> 'fontSize') <> 'number'
                                    OR (p_element ->> 'fontSize')::numeric NOT BETWEEN 3 AND 300))
       OR (p_element ? 'font' AND COALESCE(p_element ->> 'font', '') NOT IN ('sans', 'serif', 'mono', 'condensed', 'poster', 'black', 'wide', 'script'))
       OR (p_element ? 'align' AND COALESCE(p_element ->> 'align', '') NOT IN ('left', 'center', 'right'))
       OR (p_element ? 'bold' AND pg_catalog.jsonb_typeof(p_element -> 'bold') <> 'boolean')
       OR (p_element ? 'italic' AND pg_catalog.jsonb_typeof(p_element -> 'italic') <> 'boolean')
       OR (p_element ? 'valign' AND COALESCE(p_element ->> 'valign', '') NOT IN ('top', 'middle', 'bottom'))
       OR (p_element ? 'shrink' AND pg_catalog.jsonb_typeof(p_element -> 'shrink') <> 'boolean')
       OR (p_element ? 'strike' AND pg_catalog.jsonb_typeof(p_element -> 'strike') <> 'boolean')
       OR (p_element ? 'underline' AND pg_catalog.jsonb_typeof(p_element -> 'underline') <> 'boolean')
       OR (p_element ? 'upper' AND pg_catalog.jsonb_typeof(p_element -> 'upper') <> 'boolean')
       OR (p_element ? 'outline' AND (pg_catalog.jsonb_typeof(p_element -> 'outline') <> 'number'
                                      OR (p_element ->> 'outline')::numeric NOT BETWEEN 0 AND 3))
       OR (p_element ? 'spacing' AND (pg_catalog.jsonb_typeof(p_element -> 'spacing') <> 'number'
                                      OR (p_element ->> 'spacing')::numeric NOT BETWEEN -0.2 AND 1))
       OR (p_element ? 'lineHeight' AND (pg_catalog.jsonb_typeof(p_element -> 'lineHeight') <> 'number'
                                         OR (p_element ->> 'lineHeight')::numeric NOT BETWEEN 0.7 AND 3))
       OR (p_element ? 'maxLines' AND (pg_catalog.jsonb_typeof(p_element -> 'maxLines') <> 'number'
                                       OR (p_element ->> 'maxLines')::numeric NOT IN (1, 2, 3, 4, 5, 6, 7, 8, 9, 10))) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object(
      'fontSize', pg_catalog.round(COALESCE((p_element ->> 'fontSize')::numeric, 10), 1),
      'font', COALESCE(p_element ->> 'font', 'sans'), 'align', COALESCE(p_element ->> 'align', 'left'),
      'bold', COALESCE((p_element ->> 'bold')::boolean, false), 'italic', COALESCE((p_element ->> 'italic')::boolean, false))
      || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
      'valign', NULLIF(p_element ->> 'valign', 'top'), 'maxLines', (p_element ->> 'maxLines')::numeric::integer,
      'shrink', NULLIF((p_element ->> 'shrink')::boolean, false), 'strike', NULLIF((p_element ->> 'strike')::boolean, false),
      'underline', NULLIF((p_element ->> 'underline')::boolean, false), 'upper', NULLIF((p_element ->> 'upper')::boolean, false),
      'outline', NULLIF(pg_catalog.round((p_element ->> 'outline')::numeric, 2), 0), 'outlineColor', p_element ->> 'outlineColor',
      'spacing', NULLIF(pg_catalog.round((p_element ->> 'spacing')::numeric, 2), 0),
      'lineHeight', NULLIF(pg_catalog.round((p_element ->> 'lineHeight')::numeric, 2), 1.1)));
  END IF;
  IF v_type = 'text' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'text') IS DISTINCT FROM 'string'
       OR pg_catalog.length(p_element ->> 'text') NOT BETWEEN 1 AND 200 THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('text', p_element ->> 'text');
  ELSIF v_type = 'field' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'field') IS DISTINCT FROM 'string'
       OR NOT ((p_element ->> 'field') = ANY (app.label_fields()))
       OR (p_element ? 'prefix' AND (pg_catalog.jsonb_typeof(p_element -> 'prefix') <> 'string' OR pg_catalog.length(p_element ->> 'prefix') > 30))
       OR (p_element ? 'suffix' AND (pg_catalog.jsonb_typeof(p_element -> 'suffix') <> 'string' OR pg_catalog.length(p_element ->> 'suffix') > 30))
       OR (p_element ? 'smallCents' AND pg_catalog.jsonb_typeof(p_element -> 'smallCents') <> 'boolean')
       OR (p_element ? 'smallPrefix' AND pg_catalog.jsonb_typeof(p_element -> 'smallPrefix') <> 'boolean') THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object(
      'field', p_element ->> 'field', 'prefix', COALESCE(p_element ->> 'prefix', ''), 'suffix', COALESCE(p_element ->> 'suffix', ''),
      'smallCents', COALESCE((p_element ->> 'smallCents')::boolean, false))
      || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('smallPrefix', NULLIF((p_element ->> 'smallPrefix')::boolean, false)));
  ELSIF v_type = 'image' THEN
    IF pg_catalog.jsonb_typeof(p_element -> 'imageId') IS DISTINCT FROM 'string'
       OR (p_element ->> 'imageId') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       OR NOT EXISTS (SELECT 1 FROM public.label_image i
                       WHERE i.id = (p_element ->> 'imageId')::uuid AND i.economic_group_id = p_group_id AND i.deleted_at IS NULL) THEN
      RETURN NULL;
    END IF;
    IF p_element ? 'fit' AND COALESCE(p_element ->> 'fit', '') NOT IN ('contain', 'cover', 'fill') THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('imageId', p_element ->> 'imageId')
      || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object('fit', NULLIF(p_element ->> 'fit', 'contain')));
  ELSIF v_type = 'barcode' THEN
    IF (p_element ? 'numbers' AND COALESCE(p_element ->> 'numbers', '') NOT IN ('auto', 'show', 'hide'))
       OR (p_element ? 'fontSize' AND (pg_catalog.jsonb_typeof(p_element -> 'fontSize') <> 'number'
                                       OR (p_element ->> 'fontSize')::numeric NOT BETWEEN 3 AND 40)) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
      'numbers', NULLIF(p_element ->> 'numbers', 'auto'), 'fontSize', pg_catalog.round((p_element ->> 'fontSize')::numeric, 1)));
  ELSIF v_type = 'qr' THEN
    IF COALESCE(p_element ->> 'qrKind', '') NOT IN ('link', 'whatsapp', 'field')
       OR (p_element ? 'text' AND (pg_catalog.jsonb_typeof(p_element -> 'text') <> 'string' OR pg_catalog.length(p_element ->> 'text') > 300))
       OR (p_element ->> 'qrKind' = 'link' AND COALESCE(p_element ->> 'text', '') !~ '^https?://[^[:space:]]+$')
       OR (p_element ->> 'qrKind' = 'field' AND COALESCE(p_element ->> 'field', '') NOT IN ('product.barcode', 'product.code'))
       OR (p_element ? 'phone' AND (pg_catalog.jsonb_typeof(p_element -> 'phone') <> 'string' OR (p_element ->> 'phone') !~ '^([0-9]{10,13})?$')) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_strip_nulls(CASE p_element ->> 'qrKind'
      WHEN 'field' THEN pg_catalog.jsonb_build_object('qrKind', 'field', 'field', p_element ->> 'field')
      WHEN 'link' THEN pg_catalog.jsonb_build_object('qrKind', 'link', 'text', p_element ->> 'text')
      ELSE pg_catalog.jsonb_build_object('qrKind', 'whatsapp', 'text', NULLIF(p_element ->> 'text', ''), 'phone', NULLIF(p_element ->> 'phone', '')) END);
  ELSIF v_type IN ('line', 'rect', 'shape') THEN
    IF (p_element ? 'stroke' AND (pg_catalog.jsonb_typeof(p_element -> 'stroke') <> 'number'
                                 OR (p_element ->> 'stroke')::numeric NOT BETWEEN CASE v_type WHEN 'line' THEN 0.1 ELSE 0 END AND 5))
       OR (p_element ? 'dash' AND COALESCE(p_element ->> 'dash', '') NOT IN ('solid', 'dashed', 'dotted'))
       OR (v_type = 'shape' AND COALESCE(p_element ->> 'shape', '') NOT IN ('ellipse', 'star', 'burst', 'ribbon', 'balloon')) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('stroke', pg_catalog.round(COALESCE((p_element ->> 'stroke')::numeric, 0.3), 2))
      || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'dash', NULLIF(p_element ->> 'dash', 'solid'), 'shape', CASE WHEN v_type = 'shape' THEN p_element ->> 'shape' END));
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
