import { withoutConditionals } from "../clean.mjs";
import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visibilityIn } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "identifier":
    case "qualified_name":
    case "alias_qualified_name":
      return node.text;
    case "generic_name": {
      const [name, args] = named(node);
      return [name.text, ...named(args).map(type).filter(Boolean)];
    }
    case "nullable_type":
    case "ref_type":
    case "scoped_type":
      return type(field(node, "type") ?? named(node)[0]);
    case "array_type":
      return ["[]", type(field(node, "type"))].filter(Boolean);
    case "tuple_type":
      return ["tuple", ...childrenOf(node, "tuple_element").map((e) => type(field(e, "type")) ?? "object")];
    default:
      return null;
  }
}

function text(node) {
  return named(node).map((n) => (n.type === "interpolation" ? "*" : /content|escape/.test(n.type) ? n.text : "")).join("");
}

const args = (node, w) =>
  argumentsOf(node ? childrenOf(node, "argument", "attribute_argument") : [], w, (n) => {
    const name = field(n, "name");
    const parts = named(n);
    return name ? { name: name.text, value: parts.at(-1) } : { value: parts.at(-1) };
  });

const attributes = (node, w) => childrenOf(node, "attribute_list").flatMap((list) => childrenOf(list, "attribute")).map((a) => callExpr(a, ["id", field(a, "name").text], args(childOf(a, "attribute_argument_list"), w)));

function mods(node, w) {
  const words = childrenOf(node, "modifier").map((m) => m.text);
  childrenOf(node, "attribute_list").forEach((list) => w.visit(list));
  return {
    decorators: attributes(node, w),
    visibility: visibilityIn(words, w.ownerDef()?.kind === "interface" ? "public" : "private"),
    static: words.includes("static") || undefined,
    abstract: words.includes("abstract") || undefined,
    override: words.includes("override") || undefined,
  };
}

const params = (node, w) => (node ? childrenOf(node, "parameter") : []).map((p) => ({ name: field(p, "name")?.text, type: type(field(p, "type")), decorators: attributes(p, w) }));

const declareType = (kind) => (node, w) => {
  const supers = childOf(node, "base_list");
  const bases = supers ? named(supers).map((b) => type(b.type === "primary_constructor_base_type" ? named(b)[0] : b)).filter(Boolean) : [];
  const index = w.def(node, kind, field(node, "name").text, { ...mods(node, w), bases });
  w.within(index, () => {
    for (const p of params(childOf(node, "parameter_list"), w)) {
      w.def(node, "field", p.name, { type: p.type, parameter: true });
      w.typeRef(p.type, node);
    }
    if (supers) named(supers).forEach((b) => w.typeRef(type(b), b));
    w.visit(field(node, "body"));
  });
};

function method(node, w) {
  const name = field(node, "name");
  const info = mods(node, w);
  const list = field(node, "parameters") ?? childOf(node, "parameter_list");
  const declared = params(list, w);
  const returned = type(field(node, "returns") ?? field(node, "type"));
  const body = field(node, "body");
  const extended = info.static && list && childrenOf(list, "parameter").some((p) => childOf(p, "modifier")?.text === "this");
  const inType = TYPE_KINDS.includes(w.ownerDef()?.kind);
  const index = w.def(node, inType ? "method" : "function", name.text, {
    ...info,
    params: declared,
    type: returned,
    abstract: info.abstract || (w.ownerDef()?.kind === "interface" && !body) || undefined,
    extends: extended ? declared[0].type : undefined,
  });
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(returned, node);
    w.visit(childOf(node, "constructor_initializer"));
    w.visit(body);
  });
}

function variables(node, w, declare) {
  const declared = type(field(node, "type"));
  for (const d of childrenOf(node, "variable_declarator")) {
    const name = field(d, "name");
    const value = named(d).filter((n) => n.id !== name?.id).at(-1);
    if (name) declare(name.text, { type: declared, value: w.expr(value) }, d);
    const several = childOf(d, "tuple_pattern");
    if (several) named(several).forEach((part, i) => part.type === "identifier" && declare(part.text, { value: w.expr(value), part: i }, d));
    w.visit(value);
  }
  w.typeRef(declared, node);
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-c_sharp.wasm",
  clean: withoutConditionals,
  on: {
    file_scoped_namespace_declaration(node, w) {
      w.facts.module = field(node, "name").text;
      named(node).slice(1).forEach((n) => w.visit(n));
    },
    namespace_declaration(node, w) {
      const outer = w.namespace;
      w.namespace = [outer, field(node, "name").text].filter(Boolean).join(".");
      w.facts.module ??= w.namespace;
      w.visit(field(node, "body"));
      w.namespace = outer;
    },
    using_directive(node, w) {
      const alias = field(node, "name");
      const target = named(node).at(-1);
      const path = target.text;
      if (!alias || alias.id === target.id) {
        const isStatic = /^\s*(global\s+)?using\s+static\b/.test(node.text);
        return void w.import({ star: true, module: path, global: /^\s*global\b/.test(node.text) || undefined, static: isStatic || undefined }, node);
      }
      const cut = path.lastIndexOf(".");
      w.import({ name: alias.text, module: path.slice(0, cut), member: path.slice(cut + 1) }, node);
    },
    class_declaration: declareType("class"),
    struct_declaration: declareType("class"),
    record_declaration: declareType("class"),
    record_struct_declaration: declareType("class"),
    interface_declaration: declareType("interface"),
    enum_declaration: declareType("enum"),
    enum_member_declaration(node, w) {
      w.def(node, "field", field(node, "name").text, { type: w.ownerDef()?.name, static: true });
    },
    method_declaration: method,
    local_function_statement: method,
    constructor_declaration: method,
    property_declaration(node, w) {
      const declared = type(field(node, "type"));
      const value = field(node, "value");
      const index = w.def(node, "field", field(node, "name").text, { ...mods(node, w), type: declared, value: w.expr(value?.type === "arrow_expression_clause" ? named(value)[0] : value) });
      w.typeRef(declared, node);
      w.within(index, () => [field(node, "accessors"), value].forEach((n) => n && w.visit(n)));
    },
    field_declaration(node, w) {
      const info = mods(node, w);
      variables(childOf(node, "variable_declaration"), w, (name, props, at) => w.def(at, "field", name, { ...info, ...props }));
    },
    event_field_declaration(node, w) {
      const info = mods(node, w);
      variables(childOf(node, "variable_declaration"), w, (name, props, at) => w.def(at, "field", name, { ...info, ...props }));
    },
    variable_declaration: (node, w) => variables(node, w, (name, props, at) => w.local(name, props, at)),
    foreach_statement(node, w) {
      const left = field(node, "left");
      const declared = type(field(node, "type"));
      if (left?.type === "identifier") w.local(left.text, declared ? { type: declared } : { each: w.expr(field(node, "right")) }, node);
      w.visit(field(node, "right"));
      w.visit(field(node, "body"));
    },
    declaration_pattern(node, w) {
      const name = field(node, "name");
      if (name) w.local(name.text, { type: type(field(node, "type")) }, node);
      w.typeRef(type(field(node, "type")), node);
    },
    declaration_expression(node, w) {
      const name = field(node, "name");
      if (name) w.local(name.text, { type: type(field(node, "type")) }, node);
      w.typeRef(type(field(node, "type")), node);
    },
    catch_declaration(node, w) {
      const name = field(node, "name");
      if (name) w.local(name.text, { type: type(field(node, "type")) }, node);
      w.typeRef(type(field(node, "type")), node);
    },
    lambda_expression(node, w) {
      const list = field(node, "parameters");
      bindParams(!list ? [] : list.type === "parameter_list" ? params(list, w) : [{ name: list.text }], node, w);
      if (list?.type === "parameter_list") params(list, w).forEach((p) => w.typeRef(p.type, node));
      const outer = w.over;
      w.over = null;
      w.visit(field(node, "body"));
      w.over = outer;
    },
    invocation_expression(node, w) {
      const fn = field(node, "function");
      const expr = w.expr(node);
      w.call(node, expr);
      if (fn.type === "member_access_expression") w.visit(field(fn, "expression"));
      else if (fn.type === "conditional_access_expression") w.visit(field(fn, "condition"));
      else if (fn.type !== "identifier" && fn.type !== "generic_name") w.visit(fn);
      const generic = [fn, field(fn, "name")].find((n) => n?.type === "generic_name");
      if (generic) w.typeRef(type(generic).slice(1), node);
      const outer = w.over;
      w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
      w.visit(field(node, "arguments"));
      w.over = outer;
    },
    conditional_access_expression(node, w) {
      const expr = w.expr(node);
      if (expr?.[0] === "call") w.call(node, expr);
      w.visit(field(node, "condition"));
      named(node).slice(1).forEach((n) => w.visit(n));
    },
    member_binding_expression: () => {},
    object_creation_expression: create,
    implicit_object_creation_expression: (node, w) => w.children(node),
    argument: (node, w) => w.visit(named(node).at(-1)),
    typeof_expression: (node, w) => w.typeRef(type(field(node, "type")), node),
    attribute(node, w) {
      w.visit(childOf(node, "attribute_argument_list"));
    },
    return_statement: () => false,
    member_access_expression: useChain,
    generic_name: (node, w) => w.typeRef(type(node), node),
    identifier: useChain,
    qualified_name: (node, w) => w.typeRef(type(node), node),
  },
  exprs: {
    identifier: id,
    predefined_type: (n) => ["type", n.text],
    generic_name: (n) => ["id", named(n)[0].text, ...[type(n).slice(1)]],
    this: () => ["self"],
    this_expression: () => ["self"],
    base: () => ["super"],
    base_expression: () => ["super"],
    member_access_expression(n, w) {
      const name = field(n, "name");
      return ["dot", w.expr(field(n, "expression")), name.type === "generic_name" ? named(name)[0].text : name.text, ...(name.type === "generic_name" ? [type(name).slice(1)] : [])];
    },
    conditional_access_expression(n, w) {
      const base = w.expr(field(n, "condition"));
      const rest = named(n).at(-1);
      return graft(base, rest, w);
    },
    invocation_expression: (n, w) => callExpr(n, w.expr(field(n, "function")), args(field(n, "arguments"), w)),
    object_creation_expression: (n, w) => newExpr(n, type(field(n, "type")), args(field(n, "arguments"), w)),
    await_expression: inside,
    parenthesized_expression: inside,
    postfix_unary_expression: inside,
    cast_expression: (n) => ["type", type(field(n, "type"))],
    as_expression: (n) => ["type", type(field(n, "right"))],
    element_access_expression: (n, w) => ["item", w.expr(field(n, "expression"))],
    string_literal: (n) => ["str", text(n)],
    verbatim_string_literal: (n) => ["str", n.text.replace(/^@"|"$/g, "")],
    raw_string_literal: (n) => ["str", text(n)],
    interpolated_string_expression: (n) => ["str", text(n)],
    binary_expression: (n, w) => (field(n, "operator")?.text === "??" ? w.expr(field(n, "left")) : field(n, "operator")?.text === "+" ? ["join", [w.expr(field(n, "left")), w.expr(field(n, "right"))]] : null),
    conditional_expression: (n, w) => w.expr(field(n, "consequence")),
    typeof_expression: (n) => ["type", type(field(n, "type"))],
    lambda_expression: (n, w) => spanOf(n, params(field(n, "parameters")?.type === "parameter_list" ? field(n, "parameters") : null, w).map(({ name, type }) => ({ name, type }))),
    collection_expression: (n, w) => ["list", named(n).map((x) => w.expr(named(x)[0] ?? x))],
    implicit_array_creation_expression: (n, w) => ["list", named(named(n).at(-1)).map((x) => w.expr(x))],
    array_creation_expression: (n, w) => ["list", childOf(n, "initializer_expression") ? named(childOf(n, "initializer_expression")).map((x) => w.expr(x)) : []],
  },
};

function create(node, w) {
  w.call(node, w.expr(node));
  const made = type(field(node, "type"));
  if (Array.isArray(made)) w.typeRef(made.slice(1), node);
  w.visit(field(node, "arguments"));
  w.visit(field(node, "initializer"));
}

// `order?.Find(1)` holds `.Find(1)` apart from `order`.
function graft(base, node, w) {
  if (!base || !node) return null;
  if (node.type === "member_binding_expression") return ["dot", base, field(node, "name").text];
  if (node.type === "invocation_expression") {
    const fn = graft(base, field(node, "function"), w);
    return callExpr(node, fn, args(field(node, "arguments"), w));
  }
  if (node.type === "member_access_expression") return ["dot", graft(base, field(node, "expression"), w), field(node, "name").text];
  if (node.type === "element_binding_expression") return ["item", base];
  return null;
}
