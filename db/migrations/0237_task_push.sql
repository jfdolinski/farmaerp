-- Tarefas, entrega 3: aviso no Suri Equipe quando nasce uma tarefa.
--
-- O aviso vai para quem tem um dos perfis da tarefa na filial e tem aparelho com aviso ligado. Leva
-- só o tipo ("task"): o texto é fixo ("Nova tarefa para você.") e nunca traz o conteúdo. Já havendo
-- um aviso de tarefa esperando para a pessoa, fica só aquele (app.queue_push).

ALTER TABLE push_notification DROP CONSTRAINT push_notification_kind_check;
ALTER TABLE push_notification ADD CONSTRAINT push_notification_kind_check
  CHECK (kind IN ('support_message', 'release_request', 'support_call', 'task'));

CREATE FUNCTION app.task_push() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'pending' THEN
    PERFORM app.queue_push(NEW.economic_group_id, u.id, 'task', NEW.id)
       FROM public.user_account u
      WHERE u.economic_group_id = NEW.economic_group_id AND u.deleted_at IS NULL AND u.is_active
        AND EXISTS (SELECT 1 FROM app.push_devices_of(u.id))
        AND EXISTS (SELECT 1 FROM app.user_roles_at(u.id, NEW.branch_id) r WHERE r.id = ANY (NEW.role_ids));
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER task_push AFTER INSERT ON task
  FOR EACH ROW EXECUTE FUNCTION app.task_push();

-- O aviso ainda faz sentido: pessoa ativa, com a permissão (ou o perfil), e o assunto ainda pendente
-- (mensagem não lida; chamada tocando; pedido aguardando resposta; tarefa que ninguém iniciou).
CREATE OR REPLACE FUNCTION app.push_still_wanted(p_notification public.push_notification) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_notification.user_id AND u.deleted_at IS NULL AND u.is_active)
     AND CASE p_notification.kind
       WHEN 'support_message' THEN
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_message m JOIN public.support_conversation c ON c.id = m.conversation_id
            WHERE c.user_id = p_notification.user_id AND c.deleted_at IS NULL AND m.deleted_at IS NULL
              AND m.from_support AND m.seq > c.user_read_seq)
       WHEN 'support_call' THEN
         -- Só enquanto ainda toca.
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_call k
            WHERE k.id = p_notification.reference_id AND k.user_id = p_notification.user_id AND k.deleted_at IS NULL
              AND k.status = 'ringing' AND k.started_at > pg_catalog.now() - interval '45 seconds')
       WHEN 'task' THEN
         EXISTS (
           SELECT 1 FROM public.task t
            WHERE t.id = p_notification.reference_id AND t.deleted_at IS NULL AND t.status = 'pending'
              AND EXISTS (SELECT 1 FROM app.user_roles_at(p_notification.user_id, t.branch_id) r WHERE r.id = ANY (t.role_ids)))
       ELSE EXISTS (
           SELECT 1 FROM public.release_request r
            WHERE r.id = p_notification.reference_id AND r.deleted_at IS NULL AND r.status = 'pending'
              AND r.expires_at > pg_catalog.now()
              AND app.user_has_permission(p_notification.user_id, r.permission_code, r.branch_id))
     END
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
