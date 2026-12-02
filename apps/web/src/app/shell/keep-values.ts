import { type FormEvent, startTransition } from "react";

/**
 * O React limpa o formulário ao terminar uma action, e um erro faria a pessoa perder o que digitou.
 * Enviar pelo onSubmit evita isso. O botão clicado continua indo junto, para saber a intenção.
 *
 * Fica num arquivo só dele: importar de uma tela grande (como a de produtos) levaria o código dela
 * inteiro para o navegador de quem abre outra tela.
 */
export const keepValues =
  (action: (data: FormData) => void) => (event: FormEvent<HTMLFormElement>) => {
    event.preventDefault();
    const submitter = (event.nativeEvent as SubmitEvent).submitter;
    const data = new FormData(event.currentTarget, submitter);
    startTransition(() => action(data));
  };
