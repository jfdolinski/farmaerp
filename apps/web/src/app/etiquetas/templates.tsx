"use client";

import { useState } from "react";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import styles from "../terminais/page.module.css";
import { emptyTemplate, TemplateEditor } from "./editor";
import look from "./etiquetas.module.css";
import { SAMPLE_DATA, type LabelImage, type LabelTemplate } from "./label";
import { LabelView } from "./label-view";
import { MODELS } from "./models";

const mmText = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 1 });
const PX_PER_MM = 96 / 25.4;

/** Miniatura do modelo com dados de exemplo, reduzida para caber em 180 × 70 px. */
function Thumb({ template }: { template: Pick<LabelTemplate, "label_width" | "label_height" | "elements"> }) {
  const scale = Math.min(180 / (template.label_width * PX_PER_MM), 70 / (template.label_height * PX_PER_MM), 1);
  return (
    <span className={look.thumb} style={{ width: template.label_width * PX_PER_MM * scale, height: template.label_height * PX_PER_MM * scale }}>
      <div style={{ transform: `scale(${scale})` }}>
        <LabelView width={template.label_width} height={template.label_height} elements={template.elements} data={SAMPLE_DATA} />
      </div>
    </span>
  );
}

/** Modelos de etiqueta do grupo: a lista e, ao criar, alterar ou duplicar, o editor. */
export function Templates({ templates, images, branches, canManage, userId }: { templates: LabelTemplate[]; images: LabelImage[]; branches: { id: string; name: string }[]; canManage: boolean; userId: string }) {
  const [editing, setEditing] = useState<LabelTemplate | null>(null);
  const [saved, setSaved] = useState(false);
  const [gallery, setGallery] = useState(false);

  if (editing) {
    return (
      <TemplateEditor
        key={editing.id || editing.name}
        template={editing}
        images={images}
        branches={branches}
        onClose={(done) => {
          setEditing(null);
          setSaved(done);
        }}
      />
    );
  }

  const columns: DataTableColumn<LabelTemplate>[] = [
    { id: "name", label: "Modelo", text: (template) => template.name, sort: (template) => template.name },
    { id: "preview", label: "Como fica", text: () => "", sort: () => 0, render: (template) => <Thumb template={template} /> },
    {
      id: "label",
      label: "Etiqueta",
      text: (template) => `${mmText(template.label_width)} × ${mmText(template.label_height)} mm`,
      sort: (template) => template.label_width * template.label_height,
    },
    {
      id: "page",
      label: "Folha",
      text: (template) => `${mmText(template.page_width)} × ${mmText(template.page_height)} mm`,
      sort: (template) => template.page_width * template.page_height,
    },
    {
      id: "grid",
      label: "Colunas × linhas",
      text: (template) => `${template.columns} coluna(s) × ${template.rows} linha(s)`,
      sort: (template) => template.columns * template.rows,
    },
    {
      id: "status",
      label: "Situação",
      text: (template) => (template.is_active ? "Ativo" : "Inativo"),
      sort: (template) => (template.is_active ? 0 : 1),
      render: (template) => <span className={`${styles.badge} ${template.is_active ? styles.active : styles.revoked}`}>{template.is_active ? "Ativo" : "Inativo"}</span>,
    },
    ...(canManage
      ? [
          {
            id: "actions",
            label: "Ações",
            text: () => "",
            sort: () => 0,
            render: (template: LabelTemplate) => (
              <div className={styles.inline}>
                <button type="button" onClick={() => { setSaved(false); setEditing(template); }}>Alterar</button>
                <button
                  type="button"
                  className="secondary"
                  onClick={() => { setSaved(false); setEditing({ ...template, id: "", name: `${template.name} (CÓPIA)`.slice(0, 60), is_active: true }); }}
                >
                  Duplicar
                </button>
              </div>
            ),
          },
        ]
      : []),
  ];

  return (
    <div className={styles.stack}>
      {saved && <p className={styles.success}>Modelo gravado.</p>}
      {canManage && (
        <div className={styles.inline}>
          <button type="button" onClick={() => { setSaved(false); setEditing(emptyTemplate()); }}>Novo modelo em branco</button>
          <button type="button" className="secondary" aria-expanded={gallery} onClick={() => setGallery(!gallery)}>{gallery ? "Fechar modelos prontos" : "Modelos prontos"}</button>
        </div>
      )}
      {canManage && gallery && (
        <ul className={look.gallery}>
          {MODELS.map((model) => (
            <li key={model.name}>
              <div className={look.galleryView}>
                <Thumb template={{ ...model.sheet, elements: model.elements }} />
              </div>
              <strong>{model.name}</strong>
              <span className={styles.hint}>{mmText(model.sheet.label_width)} × {mmText(model.sheet.label_height)} mm. {model.about}</span>
              <button
                type="button"
                onClick={() => {
                  setSaved(false);
                  setGallery(false);
                  setEditing({ ...emptyTemplate(), ...model.sheet, name: model.name, elements: model.elements });
                }}
              >
                Usar este modelo
              </button>
            </li>
          ))}
        </ul>
      )}
      {templates.length === 0 ? (
        <p className={styles.hint}>
          Nenhum modelo de etiqueta ainda. {canManage ? "Crie o primeiro pelo botão acima." : "Peça a quem cuida do cadastro para criar um."}
        </p>
      ) : (
        <DataTable
          rows={templates}
          columns={columns}
          storageKey={`suri.tabela.etiquetas-modelos.${userId}`}
          rowKey={(template) => template.id}
          defaultSort={{ id: "name", desc: false }}
          itemLabel={["modelo", "modelos"]}
          emptyText="Nenhum modelo de etiqueta."
        />
      )}
    </div>
  );
}
