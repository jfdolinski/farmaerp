import type { ExpenseMailFile } from "./format";

const KIND_LABELS: Record<ExpenseMailFile["kind"], string> = { xml: "XML", pdf: "PDF", image: "imagem", archive: "compactado" };

/** Os anexos da fatura que chegou por e-mail: PDF e imagem abrem em outra aba; o resto baixa. */
export function MailFiles({ files }: { files: ExpenseMailFile[] }) {
  if (files.length === 0) return null;
  return (
    <>
      Anexos:{" "}
      {files.map((file, index) => (
        <span key={file.id}>
          {index > 0 && ", "}
          <a href={`/despesas/anexo/${file.id}`} target="_blank" rel="noopener noreferrer">
            {file.name}
          </a>{" "}
          ({KIND_LABELS[file.kind]}
          {file.was_read && ", lido"})
        </span>
      ))}
    </>
  );
}
