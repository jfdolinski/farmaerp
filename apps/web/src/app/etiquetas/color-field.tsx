"use client";

const COLORS: [string, string][] = [
  ["#000000", "Preto"],
  ["#ffffff", "Branco"],
  ["#d32f2f", "Vermelho"],
  ["#f57c00", "Laranja"],
  ["#ffd600", "Amarelo"],
  ["#2e7d32", "Verde"],
  ["#1565c0", "Azul"],
  ["#6a1b9a", "Roxo"],
  ["#757575", "Cinza"],
];

/** Cor pelo nome ou por uma cor qualquer. Vazio: a opção "empty" (preto, sem fundo). */
export function ColorField({
  label,
  value,
  empty,
  onChange,
}: {
  label: string;
  value: string | undefined;
  empty: string;
  onChange: (value: string | undefined) => void;
}) {
  const known = value === undefined || COLORS.some(([color]) => color === value);
  return (
    <div role="group" aria-label={label} style={{ display: "flex", flexDirection: "column", gap: "0.2rem", fontSize: "0.85rem", minWidth: 0 }}>
      <span>{label}</span>
      <span style={{ display: "flex", gap: "0.35rem", alignItems: "center" }}>
        <select aria-label={label} value={value ?? ""} onChange={(event) => onChange(event.target.value || undefined)} style={{ flex: 1, minWidth: 0 }}>
          <option value="">{empty}</option>
          {COLORS.filter(([color, name]) => name !== empty || color === value).map(([color, name]) => (
            <option key={color} value={color}>{name}</option>
          ))}
          {!known && <option value={value}>Outra ({value})</option>}
        </select>
        <input
          type="color"
          aria-label={`${label}: outra cor`}
          title="Escolher outra cor"
          value={value ?? (empty === "Preto" ? "#000000" : "#ffffff")}
          onChange={(event) => onChange(event.target.value.toLowerCase())}
          style={{ flex: "0 0 2.4rem", width: "2.4rem", padding: 2 }}
        />
      </span>
    </div>
  );
}
