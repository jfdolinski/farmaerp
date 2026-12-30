"use client";

import styles from "../terminais/page.module.css";
import look from "./etiquetas.module.css";
import type { LabelElement } from "./label";
import { layerName } from "./names";

/** Todos os elementos, do que está na frente ao que está atrás: marcar, esconder, travar e mudar a ordem. */
export function Layers({
  elements,
  selected,
  onSelect,
  onHide,
  onLock,
  onMove,
}: {
  elements: LabelElement[];
  selected: number[];
  onSelect: (index: number, add: boolean) => void;
  onHide: (index: number, hidden: boolean) => void;
  onLock: (index: number, locked: boolean) => void;
  onMove: (index: number, step: 1 | -1) => void;
}) {
  return (
    <fieldset className={styles.fieldset}>
      <legend>Camadas</legend>
      {elements.length === 0 ? (
        <p className={styles.hint}>A etiqueta ainda não tem elementos.</p>
      ) : (
        <ol className={look.layers} aria-label="Camadas, da frente para trás">
          {elements.map((element, index) => ({ element, index })).reverse().map(({ element, index }) => {
            const name = layerName(element);
            return (
              <li key={index} className={selected.includes(index) ? look.layerOn : undefined}>
                <button type="button" className={look.layerName} title={name} aria-pressed={selected.includes(index)}
                  onClick={(event) => onSelect(index, event.shiftKey || event.ctrlKey || event.metaKey)}>
                  {element.group !== undefined && <small>Grupo {element.group} · </small>}
                  {name}
                </button>
                <label><input type="checkbox" checked={!element.hidden} aria-label={`Mostrar ${name}`} onChange={(event) => onHide(index, !event.target.checked)} /> Mostrar</label>
                <label><input type="checkbox" checked={element.locked ?? false} aria-label={`Travar ${name}`} onChange={(event) => onLock(index, event.target.checked)} /> Travar</label>
                <button type="button" className={`secondary ${look.icon}`} aria-label={`Trazer ${name} para a frente`} disabled={index === elements.length - 1} onClick={() => onMove(index, 1)}>↑</button>
                <button type="button" className={`secondary ${look.icon}`} aria-label={`Enviar ${name} para trás`} disabled={index === 0} onClick={() => onMove(index, -1)}>↓</button>
              </li>
            );
          })}
        </ol>
      )}
      <p className={styles.hint}>O que está sem Mostrar também não sai na impressão. Com Shift, o clique marca vários.</p>
    </fieldset>
  );
}
