export interface Pricing {
  can_edit: boolean;
  network: { margin_percent: number | null; reference_cost: number | null } | null;
  branches: { branch_id: string; branch_name: string; margin_percent: number | null; reference_cost: number | null; own: boolean; can_edit: boolean }[];
  history: { created_at: string; branch_name: string | null; margin_percent: number | null; reference_cost: number | null; reason: string | null; user_name: string | null }[];
}

