import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visitCall, visibilityIn } from "../facts.mjs";

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
      return node.text === "var" ? null : node.text;
    case "scoped_type_identifier":
      return node.text;
    case "generic_type": {
      const [name, args] = named(node);
      return [name.text, ...named(args).map(type).filter(Boolean)];
    }
    case "array_type":
      return ["[]", type(field(node, "element"))].filter(Boolean);
    case "wildcard":
    case "annotated_type":
      return type(named(node).at(-1));
    default:
      return null;
  }
}

const text = (node) => named(node).map((n) => n.text).join("");
const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => ({ value: n }));

function annotation(node, w) {
  const list = field(node, "arguments");
  return callExpr(node, id(field(node, "name")), argumentsOf(list ? named(list) : [], w, (n) => (n.type === "element_value_pair" ? { name: field(n, "key").text, value: field(n, "value") } : { value: n })));
}

function mods(node, w) {
  const list = childOf(node, "modifiers");
  const marks = list ? childrenOf(list, "annotation", "marker_annotation") : [];
  const words = (list?.text ?? "").replace(/@[\w.]+(\([^)]*\))?/g, " ").split(/\s+/);
  marks.forEach((m) => w.visit(field(m, "arguments")));
  return {
    decorators: marks.map((m) => annotation(m, w)),
    visibility: visibilityIn(words, "package"),
    static: words.includes("static") || undefined,
    abstract: words.includes("abstract") || undefined,
    override: marks.some((m) => field(m, "name").text === "Override") || undefined,
  };
}

const params = (node, w) =>
  named(node)
    .filter((p) => ["formal_parameter", "spread_parameter"].includes(p.type))
    .map((p) => ({
      name: (field(p, "name") ?? field(childOf(p, "variable_declarator") ?? p, "name"))?.text,
      type: p.type === "spread_parameter" ? ["[]", type(named(p).find((n) => type(n)))].filter(Boolean) : type(field(p, "type")),
      rest: p.type === "spread_parameter" || undefined,
      decorators: childOf(p, "modifiers") ? childrenOf(childOf(p, "modifiers"), "annotation", "marker_annotation").map((m) => annotation(m, w)) : [],
    }));

function declareType(kind) {
  return (node, w) => {
    const supers = [field(node, "superclass"), field(node, "interfaces"), childOf(node, "extends_interfaces")].filter(Boolean).flatMap((n) => (named(n)[0]?.type === "type_list" ? named(named(n)[0]) : named(n)));
    const index = w.def(node, kind, field(node, "name").text, { ...mods(node, w), bases: supers.map(type).filter(Boolean) });
    w.within(index, () => {
      const list = field(node, "parameters");
      if (list) {
        for (const p of params(list, w)) {
          w.def(list, "field", p.name, { type: p.type });
          w.typeRef(p.type, list);
        }
      }
      supers.forEach((n) => w.typeRef(type(n), n));
      w.visit(field(node, "body"));
    });
  };
}

function method(node, w) {
  const declared = field(node, "parameters") ? params(field(node, "parameters"), w) : [];
  const owner = w.ownerDef();
  const info = mods(node, w);
  const body = field(node, "body");
  const index = w.def(node, "method", field(node, "name").text, {
    ...info,
    visibility: owner?.kind === "interface" ? "public" : info.visibility,
    abstract: info.abstract || (owner?.kind === "interface" && !body) || undefined,
    params: declared,
    type: type(field(node, "type")),
  });
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(type(field(node, "type")), node);
    w.visit(body);
  });
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-java.wasm",
  on: {
    package_declaration(node, w) {
      w.facts.module = named(node).at(-1).text;
    },
    import_declaration(node, w) {
      const path = named(node)[0].text;
      const isStatic = /^import\s+static\b/.test(node.text);
      const cut = path.lastIndexOf(".");
      if (childOf(node, "asterisk")) return void w.import({ star: true, module: path }, node);
      w.import({ name: path.slice(cut + 1), module: path.slice(0, cut), member: path.slice(cut + 1), ...(isStatic ? { static: true } : {}) }, node);
    },
    class_declaration: declareType("class"),
    record_declaration: declareType("class"),
    interface_declaration: declareType("interface"),
    annotation_type_declaration: declareType("interface"),
    enum_declaration: declareType("enum"),
    enum_constant(node, w) {
      const owner = w.ownerDef();
      w.def(node, "field", field(node, "name").text, { type: owner?.name, static: true });
      w.children(node);
    },
    field_declaration(node, w) {
      const info = mods(node, w);
      const declared = type(field(node, "type"));
      for (const d of node.childrenForFieldName("declarator")) {
        w.def(node, "field", field(d, "name").text, { ...info, type: declared, value: w.expr(field(d, "value")) });
        w.visit(field(d, "value"));
      }
      w.typeRef(declared, node);
    },
    constant_declaration(node, w) {
      for (const d of node.childrenForFieldName("declarator")) w.def(node, "field", field(d, "name").text, { type: type(field(node, "type")), value: w.expr(field(d, "value")), static: true });
      w.children(node);
    },
    method_declaration: method,
    constructor_declaration: method,
    local_variable_declaration(node, w) {
      const declared = type(field(node, "type"));
      for (const d of node.childrenForFieldName("declarator")) {
        w.local(field(d, "name").text, { type: declared, value: w.expr(field(d, "value")) }, node);
        w.visit(field(d, "value"));
      }
      w.typeRef(declared, node);
    },
    enhanced_for_statement(node, w) {
      const declared = type(field(node, "type"));
      w.local(field(node, "name").text, declared ? { type: declared } : { each: w.expr(field(node, "value")) }, node);
      w.typeRef(declared, node);
      w.visit(field(node, "value"));
      w.visit(field(node, "body"));
    },
    resource(node, w) {
      if (field(node, "name")) w.local(field(node, "name").text, { type: type(field(node, "type")), value: w.expr(field(node, "value")) }, node);
      w.children(node);
    },
    catch_formal_parameter(node, w) {
      const types = childOf(node, "catch_type");
      w.local(field(node, "name").text, { type: types ? type(named(types)[0]) : null }, node);
      return false;
    },
    type_pattern(node, w) {
      const [kind, name] = named(node);
      if (name) w.local(name.text, { type: type(kind) }, node);
      w.typeRef(type(kind), node);
    },
    instanceof_expression(node, w) {
      if (field(node, "name")) w.local(field(node, "name").text, { type: type(field(node, "right")) }, node);
      return false;
    },
    lambda_expression(node, w) {
      const list = field(node, "parameters");
      const names = list.type === "identifier" ? [{ name: list.text }] : list.type === "inferred_parameters" ? named(list).map((n) => ({ name: n.text })) : params(list, w);
      bindParams(names, node, w);
      w.visit(field(node, "body"));
    },
    method_invocation(node, w) {
      const object = field(node, "object");
      const expr = w.expr(node);
      w.call(node, expr);
      if (object) w.visit(object);
      const outer = w.over;
      w.over = object ? w.expr(object) : null;
      w.visit(field(node, "arguments"));
      w.over = outer;
    },
    object_creation_expression(node, w) {
      w.call(node, w.expr(node));
      w.typeRef(type(field(node, "type"))?.slice?.(1), node);
      w.visit(field(node, "arguments"));
      const body = childOf(node, "class_body");
      if (body) {
        const index = w.def(node, "class", `anonymous@${w.line(node)}`, { bases: [type(field(node, "type"))].filter(Boolean), anonymous: true });
        w.within(index, () => w.visit(body));
      }
    },
    explicit_constructor_invocation: (node, w) => visitCall(node, w, null, [field(node, "arguments")]),
    method_reference(node, w) {
      const [on, name] = named(node);
      if (name) w.ref(["dot", w.expr(on) ?? ["type", type(on)], name.text], node);
      else w.typeRef(type(on) ?? on?.text, node);
    },
    return_statement(node, w) {
      w.returns(w.expr(named(node)[0]));
      return false;
    },
    field_access: useChain,
    identifier: useChain,
    type_identifier: (node, w) => w.typeRef(type(node), node),
    scoped_type_identifier: (node, w) => w.typeRef(type(node), node),
    class_literal: (node, w) => w.typeRef(type(named(node)[0]), node),
  },
  exprs: {
    identifier: id,
    type_identifier: id,
    this: () => ["self"],
    super: () => ["super"],
    field_access: (n, w) => ["dot", w.expr(field(n, "object")), field(n, "field").text],
    scoped_identifier: (n, w) => ["dot", w.expr(field(n, "scope")), field(n, "name").text],
    method_invocation(n, w) {
      const object = field(n, "object");
      const name = field(n, "name");
      return callExpr(n, object ? ["dot", w.expr(object), name.text] : id(name), args(field(n, "arguments"), w));
    },
    explicit_constructor_invocation: (n, w) => callExpr(n, w.expr(field(n, "constructor")), args(field(n, "arguments"), w)),
    object_creation_expression: (n, w) => newExpr(n, type(field(n, "type")), args(field(n, "arguments"), w)),
    cast_expression: (n, w) => (type(field(n, "type")) ? ["type", type(field(n, "type"))] : w.expr(field(n, "value"))),
    parenthesized_expression: inside,
    array_access: (n, w) => ["item", w.expr(field(n, "array"))],
    string_literal: (n) => ["str", text(n)],
    element_value_array_initializer: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    array_initializer: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    class_literal: (n) => ["type", ["Class", type(named(n)[0])]],
    lambda_expression: (n) => spanOf(n),
    method_reference: (n, w) => ["ref", w.expr(named(n)[0]), named(n)[1]?.text],
    ternary_expression: (n, w) => w.expr(field(n, "consequence")) ?? w.expr(field(n, "alternative")),
    assignment_expression: (n, w) => w.expr(field(n, "right")),
    binary_expression: (n, w) => (field(n, "operator").text === "+" ? ["join", [w.expr(field(n, "left")), w.expr(field(n, "right"))]] : null),
    annotation,
    marker_annotation: annotation,
  },
};
