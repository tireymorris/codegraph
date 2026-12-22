import { argumentsOf, callExpr, childOf, childrenOf, field, id, inside, last, named, newExpr, spanOf, useChain, visitCall } from "../facts.mjs";

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
    case "qualified_type":
      return node.text;
    case "pointer_type":
    case "parenthesized_type":
    case "type_elem":
    case "negated_type":
      return type(named(node)[0]);
    case "slice_type":
    case "array_type":
      return ["[]", type(field(node, "element"))].filter(Boolean);
    case "map_type":
      return ["map", type(field(node, "key")), type(field(node, "value"))].filter(Boolean);
    case "channel_type":
      return ["chan", type(field(node, "value"))].filter(Boolean);
    case "generic_type":
      return [type(field(node, "type")), ...named(field(node, "type_arguments")).map(type)].filter(Boolean);
    default:
      return null;
  }
}

function results(node) {
  if (!node) return [];
  return node.type === "parameter_list" ? named(node).flatMap((p) => p.childrenForFieldName("name").map(() => type(field(p, "type"))).concat(p.childrenForFieldName("name").length ? [] : [type(field(p, "type"))])) : [type(node)];
}

const params = (node) =>
  named(node).flatMap((p) => p.childrenForFieldName("name").map((name) => ({ name: name.text, type: p.type.startsWith("variadic") ? ["[]", type(field(p, "type"))] : type(field(p, "type")) })));

const visibility = (name) => (/^\p{Lu}/u.test(name) ? "public" : "private");

const text = (node) => childrenOf(node, "interpreted_string_literal_content", "raw_string_literal_content").map((n) => n.text).join("");

const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => ({ value: n }));

function assign(lefts, rights, w, node, declared = null) {
  lefts.forEach((left, i) => {
    if (left.type !== "identifier" || left.text === "_") return;
    const value = rights.length === lefts.length ? w.expr(rights[i]) : w.expr(rights[0]);
    w.local(left.text, { type: declared, value, ...(rights.length === lefts.length ? {} : { part: i }) }, node);
  });
}

function values(node, kind, w) {
  const names = node.childrenForFieldName("name");
  const value = field(node, "value");
  const rights = value ? named(value) : [];
  const declared = type(field(node, "type"));
  if (w.owner !== null) assign(names, rights, w, node, declared);
  else names.forEach((name, i) => w.def(node, kind, name.text, { type: declared, value: w.expr(rights[i] ?? rights[0]), visibility: visibility(name.text) }));
  w.typeRef(declared, node);
  w.visit(value);
}

function body(node, w, index) {
  w.within(index, () => {
    for (const part of ["parameters", "result"]) {
      const list = field(node, part);
      if (list?.type === "parameter_list") named(list).forEach((p) => w.typeRef(type(field(p, "type")), p));
      else w.typeRef(type(list), node);
    }
    w.visit(field(node, "body"));
  });
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-go.wasm",
  on: {
    package_clause(node, w) {
      w.facts.module = named(node)[0].text;
    },
    import_spec(node, w) {
      const module = text(field(node, "path"));
      const name = field(node, "name")?.text;
      w.import(name === "." ? { star: true, module } : { name: name ?? null, module }, node);
    },
    function_declaration(node, w) {
      const name = field(node, "name").text;
      body(node, w, w.def(node, "function", name, { params: params(field(node, "parameters")), types: results(field(node, "result")), visibility: visibility(name) }));
    },
    method_declaration(node, w) {
      const receiver = named(field(node, "receiver"))[0];
      const owner = type(field(receiver, "type"));
      const name = field(node, "name").text;
      const self = field(receiver, "name")?.text;
      body(node, w, w.def(node, "method", name, { of: Array.isArray(owner) ? owner[0] : owner, self, params: params(field(node, "parameters")), types: results(field(node, "result")), visibility: visibility(name) }));
    },
    type_spec(node, w) {
      const name = field(node, "name").text;
      const shape = field(node, "type");
      if (shape.type === "struct_type") {
        const fields = childOf(shape, "field_declaration_list");
        const declared = fields ? childrenOf(fields, "field_declaration") : [];
        const embedded = declared.filter((f) => !field(f, "name"));
        const index = w.def(node, "class", name, { bases: embedded.map((f) => type(field(f, "type"))).filter(Boolean), visibility: visibility(name) });
        w.within(index, () => {
          for (const f of declared) {
            const tag = field(f, "tag");
            for (const n of f.childrenForFieldName("name")) w.def(f, "field", n.text, { type: type(field(f, "type")), tag: tag ? text(tag) : null });
            w.typeRef(type(field(f, "type")), f);
          }
        });
      } else if (shape.type === "interface_type") {
        const bases = childrenOf(shape, "type_elem").map(type).filter((t) => typeof t === "string");
        const index = w.def(node, "interface", name, { bases, visibility: visibility(name) });
        w.within(index, () => {
          for (const m of childrenOf(shape, "method_elem"))
            w.def(m, "method", field(m, "name").text, { abstract: true, params: params(field(m, "parameters")), types: results(field(m, "result")), visibility: visibility(field(m, "name").text) });
        });
      } else {
        const index = w.def(node, "class", name, { alias: type(shape), visibility: visibility(name) });
        w.within(index, () => w.typeRef(type(shape), node));
      }
    },
    type_alias(node, w) {
      const name = field(node, "name").text;
      w.def(node, "class", name, { alias: type(field(node, "type")), visibility: visibility(name) });
    },
    const_spec: (node, w) => values(node, "constant", w),
    var_spec: (node, w) => values(node, "constant", w),
    short_var_declaration(node, w) {
      assign(named(field(node, "left")), named(field(node, "right")), w, node);
      w.visit(field(node, "right"));
    },
    range_clause(node, w) {
      const left = field(node, "left");
      if (left) named(left).forEach((n, i) => n.type === "identifier" && n.text !== "_" && w.local(n.text, { each: w.expr(field(node, "right")), part: i, indexed: true }, node));
      w.visit(field(node, "right"));
    },
    type_switch_statement(node, w) {
      const alias = field(node, "alias");
      const name = alias ? named(alias)[0]?.text : null;
      w.visit(field(node, "value"));
      for (const branch of childrenOf(node, "type_case", "default_case")) {
        const cases = branch.childrenForFieldName("type");
        if (name && cases.length === 1) w.local(name, { type: type(cases[0]) }, branch);
        cases.forEach((c) => w.typeRef(type(c), c));
        named(branch).filter((c) => !cases.some((t) => t.id === c.id)).forEach((c) => w.visit(c));
      }
    },
    func_literal(node, w) {
      params(field(node, "parameters")).forEach((p) => w.local(p.name, { type: p.type }, node));
      named(field(node, "parameters")).forEach((p) => w.typeRef(type(field(p, "type")), p));
      w.visit(field(node, "body"));
    },
    call_expression: (node, w) => visitCall(node, w, field(node, "function"), [field(node, "arguments")]),
    composite_literal(node, w) {
      const built = type(field(node, "type"));
      if (typeof built === "string") w.call(node, w.expr(node));
      else w.typeRef(built, node);
      w.visit(field(node, "body"));
    },
    keyed_element: (node, w) => w.visit(field(node, "value")),
    return_statement(node, w) {
      const list = childOf(node, "expression_list");
      if (list) w.returns(w.expr(named(list)[0]));
      return false;
    },
    selector_expression: useChain,
    identifier: useChain,
    type_identifier: (node, w) => w.typeRef(type(node), node),
    qualified_type: (node, w) => w.typeRef(type(node), node),
  },
  exprs: {
    identifier: id,
    package_identifier: id,
    selector_expression: (n, w) => ["dot", w.expr(field(n, "operand")), field(n, "field").text],
    call_expression(n, w) {
      const fn = field(n, "function");
      if (fn.text === "new" || fn.text === "make") return ["new", type(named(field(n, "arguments"))[0]), [], {}, w.line(n)];
      return callExpr(n, w.expr(fn), args(field(n, "arguments"), w));
    },
    type_conversion_expression: (n, w) => ["type", type(field(n, "type"))],
    type_instantiation_expression: inside,
    unary_expression: inside,
    parenthesized_expression: inside,
    index_expression: (n, w) => ["item", w.expr(field(n, "operand"))],
    slice_expression: (n, w) => w.expr(field(n, "operand")),
    type_assertion_expression: (n) => ["type", type(field(n, "type"))],
    composite_literal(n, w) {
      const body = field(n, "body");
      const built = type(field(n, "type"));
      const fields = Object.fromEntries(childrenOf(body, "keyed_element").map((k) => [field(k, "key").text, w.expr(field(k, "value"))]));
      const list = childrenOf(body, "literal_element").map((x) => w.expr(x));
      return Array.isArray(built) ? ["list", list, built] : newExpr(n, built, [list, fields]);
    },
    literal_element: inside,
    interpreted_string_literal: (n) => ["str", text(n)],
    raw_string_literal: (n) => ["str", text(n)],
    binary_expression: (n, w) => (field(n, "operator")?.text === "+" ? ["join", [w.expr(field(n, "left")), w.expr(field(n, "right"))]] : null),
    func_literal: (n) => spanOf(n, params(field(n, "parameters"))),
  },
};
