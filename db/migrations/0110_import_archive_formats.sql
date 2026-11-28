-- Up Migration

-- Importação das notas do sistema anterior: além do .zip, aceita os outros formatos compactados
-- (.7z, .rar, .tar, .tar.gz/.tgz, .gz, .bz2, .tar.bz2/.tbz2). A API reconhece o formato pelo
-- conteúdo e extrai os XML; aqui fica só a regra do nome e do tamanho (até 1 GB).
CREATE OR REPLACE FUNCTION app.create_document_import(p_file_name text, p_size bigint) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_imports_manage();
  new_id uuid;
BEGIN
  IF p_file_name IS NULL OR p_file_name !~* '\.(zip|7z|rar|tar|tgz|tbz|tbz2|gz|bz2)$'
     OR p_size IS NULL OR p_size NOT BETWEEN 1 AND 1073741824 THEN
    RAISE EXCEPTION 'O arquivo de importação é inválido.' USING ERRCODE = 'FA740';
  END IF;
  INSERT INTO public.document_import (economic_group_id, file_name, size_bytes, created_by)
  VALUES (group_id, pg_catalog.btrim(p_file_name), p_size, app.current_user_id())
  RETURNING id INTO new_id;
  RETURN new_id;
END;
$$;
