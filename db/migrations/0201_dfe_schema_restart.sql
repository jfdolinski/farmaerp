-- Up Migration

-- Download das notas: recomeço depois da correção da leitura dos documentos da Sefaz.
--
-- A Sefaz manda o nome do esquema de cada documento com a extensão (procNFe_v4.00.xsd), e a API só
-- aceitava sem ela: todo documento da distribuição era ignorado, mas o NSU andava. Nenhuma nota
-- chegava pelo download e a busca pela chave parava em "a Sefaz não liberou o XML". Com a leitura
-- corrigida na API:
--   * as filiais recomeçam do NSU zero uma vez, para a Sefaz devolver o que foi ignorado (ela
--     guarda 90 dias);
--   * as buscas pela chave que pararam por excesso de tentativas voltam para a fila.
UPDATE branch_dfe_sync
   SET last_nsu = '000000000000000', max_nsu = NULL, next_run_at = now(), locked_until = NULL
 WHERE deleted_at IS NULL;

UPDATE purchase_key_request r
   SET status = 'pending', attempts = 0, finished_at = NULL, last_query_at = NULL,
       message = 'A busca foi retomada.'
 WHERE r.status = 'failed' AND r.deleted_at IS NULL AND r.invoice_id IS NULL
   AND r.message LIKE 'A Sefaz não liberou o XML depois de%'
   AND NOT EXISTS (
     SELECT 1 FROM purchase_key_request other
      WHERE other.economic_group_id = r.economic_group_id AND other.access_key = r.access_key
        AND other.status = 'pending' AND other.deleted_at IS NULL
   );
