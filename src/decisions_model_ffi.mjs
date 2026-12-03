// Collects the reads a model received while `decisions/model.run` runs it.
// The cell is closed however the model ends, and a read pushed after that
// is ignored.
//
// Cells nest when a model runs another model. `open` holds the cells open
// around the running code, outermost first, so that a model which reports
// its own reads can stop the cells around it counting what it merely asked
// for (`suspend`) and hand them what it reports when it ends (`resume`).
import { Ok, Error, toList } from "./gleam.mjs";

const open = [];

export function with_cell(body) {
  const cell = { open: true, reads: [], suspended: 0 };
  open.push(cell);
  try {
    const value = body(cell);
    return new Ok([value, toList(cell.reads)]);
  } catch (error) {
    const message =
      error && typeof error.message === "string"
        ? error.message
        : String(error);
    return new Error([message, toList(cell.reads)]);
  } finally {
    open.pop();
    cell.open = false;
  }
}

export function push(cell, ref) {
  if (cell.open && cell.suspended === 0) cell.reads.push(ref);
  return undefined;
}

// Stop every cell open around the caller counting, and return them for
// `resume`.
export function suspend() {
  const cells = open.slice();
  for (const cell of cells) cell.suspended += 1;
  return cells;
}

// Let the cells count again, and give each the reads the model reported,
// in order, at the place it ran.
export function resume(cells, reads) {
  for (const cell of cells) cell.suspended -= 1;
  for (const cell of cells) for (const ref of reads) push(cell, ref);
  return undefined;
}
