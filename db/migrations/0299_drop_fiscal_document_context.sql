-- Up Migration

-- Segurança: app.fiscal_document_context(uuid) nunca foi usada pela API (a migration 0068 trocou o
-- fluxo por app.fiscal_action_context, que confere grupo e permissão). Mas ficou como SECURITY DEFINER
-- com EXECUTE para PUBLIC e sem checar grupo nem filial: dado só o UUID de uma nota, devolvia o XML e
-- o certificado A1 cifrado (senha e arquivo), passando por cima da RLS. Sem uso, é apagada.
DROP FUNCTION IF EXISTS app.fiscal_document_context(uuid);

-- Down Migration

-- Não há volta: a função era uma brecha sem uso.
