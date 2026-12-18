"use client";

import { useState } from "react";
import styles from "../terminais/page.module.css";
import { emptyTemplate, TemplateEditor } from "./editor";
import look from "./etiquetas.module.css";
import { SAMPLE_DATA, type LabelImage, type LabelTemplate } from "./label";
import { LabelView } from "./label-view";

const mmText = (value: number) => value.toLocaleString("pt-BR", { maximumFractionDigits: 1 });
const PX_PER_MM = 96 / 25.4;

/** Miniatura do modelo com dados de exemplo, reduzida para caber em 180 × 70 px. */
function Thumb({ template }: { template: LabelTemplate }) {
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
export function Templates({ templates, images, canManage }: { templates: LabelTemplate[]; images: LabelImage[]; canManage: boolean }) {
  const [editing, setEditing] = useState<LabelTemplate | null>(null);
  const [saved, setSaved] = useState(false);

  if (editing) {
    return (
      <TemplateEditor
        key={editing.id || editing.name}
        template={editing}
        images={images}
        onClose={(done) => {
          setEditing(null);
          setSaved(done);
        }}
      />
    );
  }

  return (
    <div className={styles.stack}>
      {saved && <p className={styles.success}>Modelo gravado.</p>}
      {canManage && (
        <div className={styles.inline}>
          <button type="button" onClick={() => { setSaved(false); setEditing(emptyTemplate()); }}>Novo modelo</button>
        </div>
      )}
      {templates.length === 0 ? (
        <p className={styles.hint}>
          Nenhum modelo de etiqueta ainda. {canManage ? "Crie o primeiro pelo botão acima." : "Peça a quem cuida do cadastro para criar um."}
        </p>
      ) : (
        <div className={styles.tableWrap}>
          <table>
            <thead>
              <tr>
                <th>Modelo</th>
                <th>Como fica</th>
                <th>Etiqueta</th>
                <th>Folha</th>
                <th>Situação</th>
                {canManage && <th>Ações</th>}
              </tr>
            </thead>
            <tbody>
              {templates.map((template) => (
                <tr key={template.id}>
                  <td>{template.name}</td>
                  <td><Thumb template={template} /></td>
                  <td>{mmText(template.label_width)} × {mmText(template.label_height)} mm</td>
                  <td>
                    {mmText(template.page_width)} × {mmText(template.page_height)} mm · {template.columns} coluna(s) × {template.rows} linha(s)
                  </td>
                  <td>
                    <span className={`${styles.badge} ${template.is_active ? styles.active : styles.revoked}`}>
                      {template.is_active ? "Ativo" : "Inativo"}
                    </span>
                  </td>
                  {canManage && (
                    <td>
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
                    </td>
                  )}
                </tr>
              ))}
            </tbody>
          </table>
        </div>
      )}
    </div>
  );
}
