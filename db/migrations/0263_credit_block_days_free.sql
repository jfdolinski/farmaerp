-- Up Migration

-- Crediário: o bloqueio por atraso deixa de ter o teto de 365 dias; a filial define o prazo que
-- quiser (a partir de 1 dia, até o limite do smallint).
ALTER TABLE public.credit_policy DROP CONSTRAINT credit_policy_block_check;
ALTER TABLE public.credit_policy
  ADD CONSTRAINT credit_policy_block_check CHECK (block_after_days >= 1);
