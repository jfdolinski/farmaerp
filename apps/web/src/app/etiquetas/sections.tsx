"use client";

import { useState } from "react";
import styles from "../terminais/page.module.css";
import { Emission } from "./emission";
import { History, type LabelPrint } from "./history";
import type { LabelImage, LabelTemplate } from "./label";
import { Templates } from "./templates";

type Section = "emit" | "templates" | "history";

/** As três partes da tela de etiquetas. Ficam todas montadas para a lista da emissão não se perder ao trocar. */
export function Sections({
  templates,
  images,
  canManage,
  branches,
  prints,
  userId,
}: {
  templates: LabelTemplate[];
  images: LabelImage[];
  canManage: boolean;
  branches: { id: string; name: string }[];
  prints: LabelPrint[];
  userId: string;
}) {
  const [section, setSection] = useState<Section>(templates.some((template) => template.is_active) && branches.length > 0 ? "emit" : "templates");
  const tab = (value: Section, label: string) => (
    <button type="button" role="tab" aria-selected={section === value} className={section === value ? undefined : "secondary"} onClick={() => setSection(value)}>
      {label}
    </button>
  );
  return (
    <div className={styles.stack}>
      <div className={styles.inline} role="tablist" aria-label="Partes da tela de etiquetas">
        {tab("emit", "Emitir")}
        {tab("templates", "Modelos")}
        {tab("history", "Histórico")}
      </div>
      <div hidden={section !== "emit"}>
        <Emission templates={templates} branches={branches} />
      </div>
      <div hidden={section !== "templates"}>
        <Templates templates={templates} images={images} canManage={canManage} branches={branches} userId={userId} />
      </div>
      {section === "history" && <History prints={prints} userId={userId} />}
    </div>
  );
}
