#!/usr/bin/env node
// Reads "language<TAB>path" lines on stdin and emits one JSON line of facts per file (see tree/facts.mjs).
import { createRequire } from "node:module";
import { readFileSync } from "node:fs";
import path from "node:path";
import { Parser, Language } from "web-tree-sitter";
import { Facts, Walker } from "./tree/facts.mjs";

const requireFrom = createRequire(import.meta.url);
const root = path.resolve(process.argv[2] || process.cwd());
const parsers = new Map();

async function parserFor(lang) {
  if (parsers.has(lang)) return parsers.get(lang);
  const { default: adapter } = await import(`./tree/languages/${lang}.mjs`);
  const parser = new Parser();
  parser.setLanguage(await Language.load(requireFrom.resolve(adapter.grammar)));
  const entry = { adapter, parser };
  parsers.set(lang, entry);
  return entry;
}

function unreadable(tree) {
  if (!tree.rootNode.hasError) return 0;
  return new Set(tree.rootNode.descendantsOfType("ERROR").flatMap((e) => Array.from({ length: e.endPosition.row - e.startPosition.row + 1 }, (_, i) => e.startPosition.row + i))).size;
}

// When the grammar can't read a file, an adapter's `clean` version of it may do better.
function parse(source, parser, adapter) {
  const tree = parser.parse(source);
  const lines = adapter.clean ? unreadable(tree) : 0;
  if (lines === 0) return tree;
  const cleaned = parser.parse(adapter.clean(source));
  const [better, worse] = unreadable(cleaned) < lines ? [cleaned, tree] : [tree, cleaned];
  worse.delete();
  return better;
}

await Parser.init();
const list = readFileSync(0, "utf8").split("\n").filter(Boolean);
for (const entry of list) {
  const [lang, file, grammar = lang] = entry.split("\t");
  const facts = new Facts(file, lang);
  try {
    const { adapter, parser } = await parserFor(grammar);
    const source = readFileSync(path.join(root, file), "utf8").replace(/^\uFEFF/, "");
    const tree = parse(adapter.prepare ? adapter.prepare(source, file) : source, parser, adapter);
    const walker = new Walker(facts, adapter, source);
    walker.visit(tree.rootNode);
    adapter.finish?.(source, file, walker);
    tree.delete();
  } catch (error) {
    facts.errors.push(String(process.env.CG_DEBUG ? error.stack : error.message).slice(0, 600));
  }
  process.stdout.write(`${JSON.stringify(facts)}\n`);
}
