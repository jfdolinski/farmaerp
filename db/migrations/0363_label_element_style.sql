-- Up Migration

-- Etiquetas: mais opções de aparência nos elementos (pedido de 29/12/2026, entrega 1).
-- Além do que já havia (0273), o elemento pode ter:
--   todos: turn (giro de 0, 90, 180 ou 270 graus; x, y, w e h são a área ocupada depois do giro) e
--          tilt (inclinação de -45 a 45 graus em volta do centro).
--   texto, campo, linha e retângulo: color (letra ou traço). Menos na linha: background e radius (canto, em mm).
--   texto e campo: valign, shrink (diminui a letra até caber), maxLines (1 a 10) e strike (riscado).
--   campo: smallPrefix (o texto de antes menor, para o "R$"). Retângulo: stroke 0 é sem contorno.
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
     OR v_type IS NULL OR v_type NOT IN ('text', 'field', 'image', 'barcode', 'line', 'rect') THEN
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
                                 OR (p_element ->> 'tilt')::numeric NOT BETWEEN -45 AND 45)) THEN
    RETURN NULL;
  END IF;
  v_result := v_result || pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
    'turn', NULLIF((p_element ->> 'turn')::numeric::integer, 0),
    'tilt', NULLIF(pg_catalog.round((p_element ->> 'tilt')::numeric, 1), 0)));
  IF v_type IN ('text', 'field', 'line', 'rect') THEN
    FOREACH v_key IN ARRAY ARRAY['color', 'background'] LOOP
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
       OR (p_element ? 'font' AND COALESCE(p_element ->> 'font', '') NOT IN ('sans', 'serif', 'mono', 'condensed'))
       OR (p_element ? 'align' AND COALESCE(p_element ->> 'align', '') NOT IN ('left', 'center', 'right'))
       OR (p_element ? 'bold' AND pg_catalog.jsonb_typeof(p_element -> 'bold') <> 'boolean')
       OR (p_element ? 'italic' AND pg_catalog.jsonb_typeof(p_element -> 'italic') <> 'boolean')
       OR (p_element ? 'valign' AND COALESCE(p_element ->> 'valign', '') NOT IN ('top', 'middle', 'bottom'))
       OR (p_element ? 'shrink' AND pg_catalog.jsonb_typeof(p_element -> 'shrink') <> 'boolean')
       OR (p_element ? 'strike' AND pg_catalog.jsonb_typeof(p_element -> 'strike') <> 'boolean')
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
      'shrink', NULLIF((p_element ->> 'shrink')::boolean, false), 'strike', NULLIF((p_element ->> 'strike')::boolean, false)));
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
    v_result := v_result || pg_catalog.jsonb_build_object('imageId', p_element ->> 'imageId');
  ELSIF v_type IN ('line', 'rect') THEN
    IF p_element ? 'stroke' AND (pg_catalog.jsonb_typeof(p_element -> 'stroke') <> 'number'
                                 OR (p_element ->> 'stroke')::numeric NOT BETWEEN CASE v_type WHEN 'rect' THEN 0 ELSE 0.1 END AND 5) THEN
      RETURN NULL;
    END IF;
    v_result := v_result || pg_catalog.jsonb_build_object('stroke', pg_catalog.round(COALESCE((p_element ->> 'stroke')::numeric, 0.3), 2));
  END IF;
  RETURN v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
