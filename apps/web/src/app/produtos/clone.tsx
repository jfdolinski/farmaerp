"use client";

import { useActionState, useRef, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { cloneProduct, ProductFormState } from "./actions";
import styles from "../terminais/page.module.css";

/**
 * Clonar o cadastro (quem cadastra produto): pede a descrição do produto novo e, se quiser, o código
 * de barras. Ao confirmar, abre o produto novo.
 */
export function CloneProductButton({ productId, displayName }: { productId: string; displayName: string }) {
  const details = useRef<HTMLDetailsElement>(null);
  // Trocar a chave remonta o formulário: os campos voltam ao valor inicial e o erro some.
  const [formKey, setFormKey] = useState(0);
  const cancel = () => {
    if (details.current) details.current.open = false;
    setFormKey((key) => key + 1);
  };
  return (
    <details ref={details} className={styles.reason}>
      <summary>Clonar</summary>
      <CloneForm key={formKey} productId={productId} displayName={displayName} onCancel={cancel} />
    </details>
  );
}

function CloneForm({
  productId,
  displayName,
  onCancel,
}: {
  productId: string;
  displayName: string;
  onCancel: () => void;
}) {
  const [result, action, pending] = useActionState<ProductFormState, FormData>(cloneProduct, {});
  return (
    <form action={action} className={styles.rowForm}>
      <input type="hidden" name="id" value={productId} />
      <label>
        Descrição do produto novo
        <input
          name="displayName"
          required
          maxLength={200}
          size={50}
          defaultValue={`${displayName} (CÓPIA)`.slice(0, 200)}
        />
      </label>
      <div className={styles.inline}>
        <label>
          Código de barras (opcional)
          <input name="barcode" maxLength={13} inputMode="numeric" pattern="[0-9]{1,13}" title="Só números, até 13 dígitos" />
        </label>
        <label className={styles.check}>
          <input type="checkbox" name="barcodeIsInternal" />
          Código interno da loja
        </label>
      </div>
      <p className={styles.hint}>
        Copia todo o cadastro, a tributação, os preços e as regras do produto. Não copia os descontos, os códigos
        de barras, os códigos de fornecedor, o número do MS, o estoque nem o histórico. Sem código de barras, o produto novo
        recebe um código interno.
      </p>
      <div className={styles.inline}>
        <button type="submit" disabled={pending}>
          {pending ? "Clonando..." : "Clonar produto"}
        </button>
        <button type="button" onClick={onCancel} disabled={pending}>
          Cancelar
        </button>
      </div>
      <ErrorNotice error={result.error} />
    </form>
  );
}
