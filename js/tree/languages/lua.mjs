import { argumentsOf, callExpr, childOf, field, id, named, spanOf, useChain, visitCall } from "../facts.mjs";

const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => ({ value: n }));
const params = (node) => (node ? node.childrenForFieldName("name").map((n) => ({ name: n.text })) : []);

function define(node, w, target, list, body) {
  let name;
  let of = null;
  if (target.type === "identifier") name = target.text;
  else {
    of = field(target, "table").text;
    name = (field(target, "field") ?? field(target, "method")).text;
  }
  const exported = of && of === w.exportedTable;
  const index = w.def(node, "function", name, { params: params(list), of: exported ? null : of, table: of, visibility: of ? "public" : "private", parent: null });
  w.within(index, () => {
    if (target.type === "method_index_expression" || (of && params(list)[0]?.name === "self")) w.local("self", { value: id(field(target, "table")) }, node);
    w.visit(body);
  });
}

// `require` itself or a project's own wrapper around it.
const loads = (expr) => expr?.[1]?.[0] === "id" && /require|_module$/.test(expr[1][1]);

const passOn = (name, value, w) => {
  if (["identifier", "dot_index_expression"].includes(value?.type)) (w.facts.meta.exports ||= {})[name] = w.expr(value);
};

// `return { stop = cmd.stop }` passes another module's function on.
function exportFields(table, w) {
  for (const entry of named(table)) {
    const name = field(entry, "name");
    const value = field(entry, "value");
    if (name?.type !== "identifier") continue;
    if (value?.type === "function_definition") define(entry, w, name, field(value, "parameters"), field(value, "body"));
    else passOn(name.text, value, w);
  }
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-lua.wasm",
  on: {
    chunk(node, w) {
      const last = named(node).at(-1);
      const result = last?.type === "return_statement" ? named(named(last)[0] ?? last)[0] : null;
      w.exportedTable = result?.type === "identifier" ? result.text : null;
      w.facts.meta.table = w.exportedTable ?? undefined;
      if (result?.type === "table_constructor") exportFields(result, w);
      return false;
    },
    function_declaration: (node, w) => define(node, w, field(node, "name"), field(node, "parameters"), field(node, "body")),
    assignment_statement(node, w) {
      const targets = named(childOf(node, "variable_list"));
      const list = childOf(node, "expression_list");
      const values = list ? named(list) : [];
      targets.forEach((target, i) => {
        const value = values[i];
        if (value?.type === "function_definition" && ["identifier", "dot_index_expression"].includes(target.type)) return define(node, w, target, field(value, "parameters"), field(value, "body"));
        const made = value?.type === "function_call" ? w.expr(value) : null;
        if (made && loads(made) && made[2][0]?.[0] === "str" && target.type === "identifier") return w.import({ name: target.text, module: made[2][0][1] }, node);
        if (target.type === "dot_index_expression" && field(target, "table").text === w.exportedTable) passOn(field(target, "field").text, value, w);
        // A table at the top of a file is a namespace for the functions defined on it.
        const namespace = value?.type === "table_constructor" && w.owner === null;
        if (target.type === "identifier" && target.text !== w.exportedTable && !namespace) w.local(target.text, { value: w.expr(value) }, node);
        if (value) w.visit(value);
      });
    },
    function_definition(node, w) {
      params(field(node, "parameters")).forEach((p) => w.local(p.name, {}, node));
      w.visit(field(node, "body"));
    },
    function_call(node, w) {
      const expr = w.expr(node);
      if (loads(expr) && expr[2][0]?.[0] === "str") w.import({ name: `require@${expr[2][0][1]}`, module: expr[2][0][1] }, node);
      visitCall(node, w, field(node, "name"), [field(node, "arguments")]);
    },
    dot_index_expression: useChain,
    identifier: useChain,
  },
  exprs: {
    identifier: id,
    dot_index_expression: (n, w) => ["dot", w.expr(field(n, "table")), field(n, "field").text],
    method_index_expression: (n, w) => ["dot", w.expr(field(n, "table")), field(n, "method").text],
    function_call: (n, w) => callExpr(n, w.expr(field(n, "name")), args(field(n, "arguments"), w)),
    string: (n) => ["str", field(n, "content")?.text ?? ""],
    function_definition: (n) => spanOf(n),
  },
};
