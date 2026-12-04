// Collects the reads a model received while `decisions/model.run` runs it.
// The cell is closed however the model ends, and a read pushed after that
// is ignored.
//
// Cells nest when a model runs another model. `open` holds the cells open
// around the running code, outermost first, so that a model which reports
// its own reads can stop the cells around it counting what it merely asked
// for (`suspend`) and hand them what it reports when it ends (`resume`).
//
// A run's snapshot holds the first content each read's name and argument
// answered with. It is forgotten when the run ends, and a read after that
// falls through to the sources.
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

// One process on JavaScript: the cells open now are the cells open later
// only while the run lasts, so `inside` runs the body with them.
export function open_now() {
  return open.slice();
}

export function inside(cells, body) {
  const before = open.splice(0, open.length, ...cells);
  try {
    return body();
  } finally {
    open.splice(0, open.length, ...before);
  }
}

export function inside_run() {
  return open.length > 0;
}

export function with_snapshot(body) {
  const snapshot = { open: true, held: new Map() };
  try {
    return body(snapshot);
  } finally {
    snapshot.open = false;
    snapshot.held = new Map();
  }
}

// A name and an argument as one key that no other pair gives.
function key(name, argument) {
  return `${name.length}:${name}${argument}`;
}

export function remembered(snapshot, name, argument) {
  const k = key(name, argument);
  if (snapshot.open && snapshot.held.has(k)) {
    return new Ok(snapshot.held.get(k));
  }
  return new Error(undefined);
}

export function remember(snapshot, name, argument, captured) {
  if (!snapshot.open) return captured;
  const k = key(name, argument);
  if (!snapshot.held.has(k)) snapshot.held.set(k, captured);
  return snapshot.held.get(k);
}
