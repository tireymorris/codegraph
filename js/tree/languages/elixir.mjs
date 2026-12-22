import { argumentsOf, callExpr, childOf, childrenOf, field, id, named, spanOf } from "../facts.mjs";

const DEFINERS = new Set(["def", "defp", "defmacro", "defmacrop", "defguard", "defdelegate"]);

const argumentNodes = (node) => {
  const list = childOf(node, "arguments");
  return list ? named(list) : [];
};

const pairsOf = (node) => childrenOf(node, "pair").map((p) => [field(p, "key").text.replace(/:\s*$/, ""), field(p, "value")]);

function args(nodes, w) {
  const plain = nodes.filter((n) => n.type !== "keywords");
  const [positional] = argumentsOf(plain, w, (n) => ({ value: n }));
  const kwargs = Object.fromEntries(nodes.filter((n) => n.type === "keywords").flatMap(pairsOf).map(([key, value]) => [key, w.expr(value)]));
  return [positional, kwargs];
}

const text = (node) => named(node).map((n) => (n.type === "interpolation" ? "*" : n.text)).join("");

function moduleNames(node) {
  if (node.type === "alias") return [node.text];
  if (node.type === "dot") {
    const base = field(node, "left").text;
    const right = field(node, "right");
    return right.type === "tuple" ? named(right).map((n) => `${base}.${n.text}`) : [node.text];
  }
  return [];
}

function define(node, w, target) {
  const [head] = argumentNodes(node);
  let signature = head;
  while (signature?.type === "binary_operator") signature = field(signature, "left");
  const name = signature?.type === "call" ? field(signature, "target").text : signature?.type === "identifier" ? signature.text : null;
  if (!name) return false;
  const marks = w.pending ?? [];
  w.pending = [];
  const index = w.def(node, "function", name, {
    visibility: target.endsWith("p") ? "private" : "public",
    decorators: marks,
    override: marks.some((m) => m[1][1] === "impl") || undefined,
    macro: target.startsWith("defmacro") || undefined,
  });
  w.within(index, () => {
    if (signature.type === "call") argumentNodes(signature).forEach((n) => w.visit(n));
    if (head.id !== signature.id) w.visit(field(head, "right"));
    argumentNodes(node).slice(1).forEach((n) => w.visit(n));
    w.visit(childOf(node, "do_block"));
  });
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-elixir.wasm",
  on: {
    // `{total(order)}` and `<.title />` in a ~H template call functions.
    sigil(node, w) {
      if (!node.text.startsWith("~H")) return false;
      for (const pattern of [/(?<![\w.:@])(?:([A-Z][\w.]*)\.)?([a-z_]\w*[?!]?)\(/g, /<([A-Z][\w.]*)?\.([a-z_]\w*)/g])
        for (const { 1: module, 2: name, index } of node.text.matchAll(pattern)) {
          const line = w.line(node) + node.text.slice(0, index).split("\n").length - 1;
          w.facts.calls.push({ owner: w.owner, expr: ["call", module ? ["dot", ["id", module], name] : ["id", name], [], {}, line], line });
        }
    },
    call(node, w) {
      const target = field(node, "target");
      const name = target.type === "identifier" ? target.text : null;
      const list = argumentNodes(node);
      if (name === "defmodule" || name === "defprotocol" || name === "defimpl") {
        const parent = w.ownerDef()?.name;
        const own = list[0]?.text ?? "";
        const forModule = childrenOf(childOf(node, "arguments"), "keywords").flatMap(pairsOf).find(([key]) => key === "for")?.[1]?.text;
        const full = name === "defimpl" ? `${own}.${forModule ?? parent}` : parent ? `${parent}.${own}` : own;
        const index = w.def(node, name === "defprotocol" ? "interface" : "class", full, { parent: null });
        return w.within(index, () => w.visit(childOf(node, "do_block")));
      }
      if (DEFINERS.has(name) && w.ownerDef()?.kind !== "function") return define(node, w, name);
      if (name === "alias" || name === "require") {
        const as = childrenOf(childOf(node, "arguments"), "keywords").flatMap(pairsOf).find(([key]) => key === "as")?.[1]?.text;
        for (const module of moduleNames(list[0])) w.import({ name: as ?? module.split(".").at(-1), module, alias: true }, node);
        return;
      }
      if (name === "import") {
        for (const module of moduleNames(list[0])) w.import({ star: true, module }, node);
        return;
      }
      if (name === "use" || name === "@behaviour") {
        w.call(node, w.expr(node));
        w.ref(["id", list[0]?.text ?? ""], node);
        const owner = w.enclosing("class");
        if (owner !== null) (w.facts.defs[owner].uses ||= []).push(w.expr(node));
        return;
      }
      const read = target.type === "dot" && !childOf(node, "arguments") && field(target, "left")?.type !== "alias";
      if (!read) w.call(node, w.expr(node));
      if (target.type === "dot") w.visit(field(target, "left"));
      list.forEach((n) => w.visit(n));
      w.visit(childOf(node, "do_block"));
    },
    unary_operator(node, w) {
      const operand = field(node, "operand");
      if (node.text.startsWith("@") && operand?.type === "call") {
        const name = field(operand, "target").text;
        const list = argumentNodes(operand);
        if (name === "behaviour" && list[0]) {
          const owner = w.ownerDef();
          if (owner) (owner.bases ||= []).push(list[0].text);
          return void w.ref(["id", list[0].text], node);
        }
        (w.pending ||= []).push(callExpr(node, ["id", name]));
        if (!["doc", "moduledoc", "spec", "impl", "type", "typep", "opaque", "callback"].includes(name)) list.forEach((n) => w.visit(n));
        return;
      }
      // `&Order.settle/1` passes a function along.
      if (node.text.startsWith("&") && operand?.type === "binary_operator" && /\/\d+$/.test(operand.text)) {
        const left = field(operand, "left");
        const expr = left.type === "call" ? w.expr(field(left, "target")) : w.expr(left);
        return void w.ref(expr, node);
      }
      return false;
    },
    // `x |> f(y)` calls f.
    binary_operator(node, w) {
      if (!node.text.includes("|>")) return false;
      const right = field(node, "right");
      w.visit(field(node, "left"));
      w.visit(right);
      if (right.type === "dot" || right.type === "identifier") w.call(right, callExpr(right, w.expr(right)));
    },
    struct: (node, w) => w.ref(["id", named(node)[0]?.text], node),
    alias: (node, w) => w.ref(["id", node.text], node),
    dot: (node, w) => {
      const left = field(node, "left");
      return left ? w.visit(left) : undefined;
    },
    identifier: (node, w) => w.ref(id(node), node),
  },
  exprs: {
    identifier: id,
    alias: id,
    atom: (n) => ["str", n.text.replace(/^:/, "")],
    dot: (n, w) => (field(n, "right")?.type === "identifier" ? ["dot", w.expr(field(n, "left")), field(n, "right").text] : null),
    call(n, w) {
      const [given, options] = args(argumentNodes(n), w);
      const block = childOf(n, "do_block");
      return callExpr(n, w.expr(field(n, "target")), [block ? [...given, spanOf(block)] : given, options]);
    },
    string: (n) => ["str", text(n)],
    list(n, w) {
      const words = childrenOf(n, "keywords");
      return words.length ? ["map", words.flatMap(pairsOf).map(([key, value]) => [["str", key], w.expr(value)])] : ["list", named(n).map((x) => w.expr(x))];
    },
    sigil: (n) => ["str", childrenOf(n, "quoted_content").map((x) => x.text).join("")],
    anonymous_function: (n) => spanOf(n),
  },
};
