"use server";

import { refresh } from "next/cache";
import { redirect } from "next/navigation";
import { apiFetch, type ApiError } from "@/lib/api";
import type { MergeCounts } from "./kinds";

export interface MergeState {
  error?: ApiError;
  preview?: MergeCounts;
  done?: MergeCounts;
}

function failure(error: ApiError): MergeState {
  if (error.code === "FA402") redirect(`/login?next=${encodeURIComponent("/mesclar")}&expired=1`);
  if (error.code === "FA403") redirect("/trocar-senha");
  return { error };
}

function choiceOf(form: FormData) {
  return {
    kind: String(form.get("kind") ?? ""),
    keep: String(form.get("keep") ?? ""),
    remove: form.getAll("remove").map(String),
  };
}

/** Prévia (step=preview) ou mesclagem confirmada (step=merge). */
export async function mergeStep(_previous: MergeState, form: FormData): Promise<MergeState> {
  const confirm = form.get("step") === "merge";
  const result = await apiFetch<MergeCounts>(confirm ? "/admin/registry-merge" : "/admin/registry-merge/preview", {
    method: "POST",
    body: choiceOf(form),
  });
  if (!result.ok) return failure(result.error);
  if (!confirm) return { preview: result.data };
  refresh();
  return { done: result.data };
}
