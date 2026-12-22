import tsx from "./typescript.mjs";

const blank = (text) => text.replace(/[^\n]/g, " ");

// Leaves only the script of a Vue, Svelte or Astro file, each line and column where it was.
function scriptOf(source, file) {
  if (file.endsWith(".astro")) {
    const [front] = source.match(/^\s*---\n[\s\S]*?\n---/) ?? [""];
    return front.replace(/---/g, "   ") + blank(source.slice(front.length));
  }
  let kept = "";
  let at = 0;
  for (const match of source.matchAll(/(<script\b[^>]*>)([\s\S]*?)<\/script>/g)) {
    const start = match.index + match[1].length;
    kept += blank(source.slice(at, start)) + match[2];
    at = start + match[2].length;
  }
  return kept + blank(source.slice(at));
}

const markupOf = (source, file) => (file.endsWith(".astro") ? source.replace(/^\s*---\n[\s\S]*?\n---/, blank) : source.replace(/<script\b[\s\S]*?<\/script>|<style\b[\s\S]*?<\/style>/g, blank));

export default {
  ...tsx,
  prepare: scriptOf,
  // Components and names the markup uses.
  finish(source, file, w) {
    if (file.endsWith(".vue")) return;
    const known = new Set([...w.facts.imports, ...w.facts.defs].map((each) => each.name));
    markupOf(source, file)
      .split("\n")
      .forEach((line, row) => {
        const at = { startPosition: { row } };
        for (const [, name] of line.matchAll(/<([A-Z]\w*(?:\.\w+)*)/g)) w.ref(name.split(".").reduce((expr, part) => (expr ? ["dot", expr, part] : ["id", part]), null), at);
        for (const [, code] of line.matchAll(/\{([^{}]*)\}/g))
          for (const [, name, open] of code.matchAll(/(?<![\w.'"`$])([A-Za-z_]\w*)\b(\s*\()?/g)) {
            if (!known.has(name)) continue;
            if (open) w.facts.calls.push({ owner: null, expr: ["call", ["id", name], [], {}, row + 1], line: row + 1 });
            else w.ref(["id", name], at);
          }
      });
  },
};
