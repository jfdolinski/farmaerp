import assert from "node:assert/strict";
import { test } from "node:test";
import { limitSelection } from "./selection-limit.ts";

test("até o teto passa inteira; acima, ficam as primeiras marcadas", () => {
  assert.deepEqual(limitSelection(new Set(["a", "b"]), 2), { selected: new Set(["a", "b"]), cut: 0 });
  assert.deepEqual(limitSelection(new Set(["a", "b", "c", "d"]), 3), { selected: new Set(["a", "b", "c"]), cut: 1 });
  assert.deepEqual(limitSelection(new Set(), 3), { selected: new Set(), cut: 0 });
});
