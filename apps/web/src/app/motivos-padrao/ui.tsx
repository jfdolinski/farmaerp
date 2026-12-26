"use client";

import Link from "next/link";
import { useActionState, useEffect, useState } from "react";
import { ErrorNotice } from "../error-notice";
import { DataTable, type DataTableColumn } from "../shell/data-table";
import { textColumn } from "../shell/data-table-columns";
import { keepValues } from "../shell/keep-values";
import { forgetReasons } from "../shell/reason-input";
import styles from "../terminais/page.module.css";
import { type ReasonState, saveReason } from "./actions";
import own from "./page.module.css";
import { ALL_PLACES, misfits, placeGroups, placeNames, type ReasonOption } from "./places";

export interface ReasonRow extends ReasonOption {
  id: string;
  active: boolean;
  updated_at: string;
}

const toggled = (set: string[], code: string, on: boolean) => (on ? [...set.filter((item) => item !== code), code] : set.filter((item) => item !== code));

/** Cadastro (sem row) ou alteração de um motivo: o texto, as telas e em quais já vem marcado. */
export function ReasonEditor({ row, platform }: { row?: ReasonRow; platform: boolean }) {
  const [state, action, pending] = useActionState<ReasonState, FormData>(saveReason, {});
  const [seen, setSeen] = useState(state);
  const [text, setText] = useState(row?.reason ?? "");
  const [all, setAll] = useState(row?.places.includes(ALL_PLACES) ?? false);
  // As telas que esta versão não conhece continuam na lista, para salvar não as tirar.
  const [places, setPlaces] = useState(row?.places.filter((code) => code !== ALL_PLACES) ?? (platform ? ["platform.enter"] : []));
  const [defaults, setDefaults] = useState(row?.default_places ?? []);
  if (seen !== state) {
    setSeen(state);
    if (state.done && !row) {
      setText("");
      setDefaults([]);
    }
  }
  useEffect(() => {
    if (state.done) forgetReasons();
  }, [state]);
  const chosen = all ? [ALL_PLACES] : places;
  const wrong = misfits(text, chosen, platform);

  return (
    <form action={action} onSubmit={keepValues(action)} className={styles.stack}>
      {row && <input type="hidden" name="id" value={row.id} />}
      {platform && <input type="hidden" name="platform" value="1" />}
      {chosen.map((code) => (
        <input key={code} type="hidden" name="places" value={code} />
      ))}
      {defaults
        .filter((code) => all || places.includes(code))
        .map((code) => (
          <input key={code} type="hidden" name="defaultPlaces" value={code} />
        ))}
      <div className={styles.inline}>
        <label>
          Motivo
          <input name="text" required minLength={3} maxLength={255} size={44} value={text} onChange={(event) => setText(event.target.value)} />
        </label>
        {row && (
          <label>
            Situação
            <select name="active" defaultValue={row.active ? "true" : "false"}>
              <option value="true">Ativo</option>
              <option value="false">Desativado</option>
            </select>
          </label>
        )}
      </div>
      <label className={styles.check}>
        <input type="checkbox" checked={all} onChange={(event) => setAll(event.target.checked)} />
        Aparece em todas as telas, inclusive nas que forem criadas depois
      </label>
      <div className={own.groups}>
        {placeGroups(platform).map(({ group, places: items }) => (
          <fieldset key={group} className={own.group}>
            <legend>{group}</legend>
            {items.map(({ code, place }) => {
              const on = all || places.includes(code);
              return (
                <div key={code} className={own.place}>
                  <label className={styles.check}>
                    <input type="checkbox" checked={on} disabled={all} onChange={(event) => setPlaces(toggled(places, code, event.target.checked))} />
                    {place.name}
                  </label>
                  {on && !place.noDefault && (
                    <label className={`${styles.check} ${own.preset}`}>
                      <input
                        type="checkbox"
                        checked={defaults.includes(code)}
                        onChange={(event) => setDefaults(toggled(defaults, code, event.target.checked))}
                      />
                      Já vem marcado
                    </label>
                  )}
                </div>
              );
            })}
          </fieldset>
        ))}
      </div>
      {wrong.length > 0 && (
        <p className={styles.warning} role="status">
          Pelo tamanho do texto, este motivo não vai aparecer em: {wrong.join(", ")}.
        </p>
      )}
      <div>
        <button type="submit" disabled={pending || chosen.length === 0}>
          {pending ? "Salvando..." : row ? "Salvar" : "Cadastrar"}
        </button>
      </div>
      {chosen.length === 0 && <p className={styles.hint}>Marque pelo menos uma tela.</p>}
      <ErrorNotice error={state.error} />
      {state.done && (
        <p className={styles.success} role="status">
          {row ? "Motivo salvo." : "Motivo cadastrado."}
        </p>
      )}
    </form>
  );
}

/** Os motivos na tabela padrão; `edit` é o endereço que abre a alteração, terminado em "editar=". */
export function ReasonTable({ rows, edit, userId, platform }: { rows: ReasonRow[]; edit: string; userId: string; platform: boolean }) {
  const wrapped = (id: string, label: string, names: (row: ReasonRow) => string[]): DataTableColumn<ReasonRow> => ({
    ...textColumn<ReasonRow>(id, label, (row) => names(row).join(", ")),
    render: (row) => <div className={styles.wrapCell}>{names(row).join(", ")}</div>,
  });
  const columns: DataTableColumn<ReasonRow>[] = [
    { ...textColumn<ReasonRow>("reason", "Motivo", (row) => row.reason), render: (row) => <div className={styles.wrapCell}>{row.reason}</div> },
    wrapped("places", "Onde aparece", (row) => placeNames(row.places)),
    wrapped("defaults", "Já vem marcado", (row) => placeNames(row.default_places)),
    textColumn("active", "Situação", (row) => (row.active ? "Ativo" : "Desativado")),
    { id: "actions", label: "Ações", text: () => "", sort: () => 0, render: (row) => <Link href={`${edit}${row.id}`}>Alterar</Link> },
  ];
  return (
    <DataTable
      rows={rows}
      columns={columns}
      storageKey={`suri.tabela.motivos-padrao${platform ? "-plataforma" : ""}.${userId}`}
      rowKey={(row) => row.id}
      defaultSort={{ id: "reason", desc: false }}
      itemLabel={["motivo", "motivos"]}
      emptyText="Nenhum motivo cadastrado."
    />
  );
}
