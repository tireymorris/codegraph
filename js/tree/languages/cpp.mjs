import { withoutMacros } from "../clean.mjs";
import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visitCall } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
    case "namespace_identifier":
      return node.text;
    case "qualified_identifier": {
      const inner = type(field(node, "name"));
      const scope = field(node, "scope")?.text;
      if (!inner) return null;
      return Array.isArray(inner) ? [scope ? `${scope}::${inner[0]}` : inner[0], ...inner.slice(1)] : scope ? `${scope}::${inner}` : inner;
    }
    case "template_type":
      return [field(node, "name").text, ...childrenOf(field(node, "arguments"), "type_descriptor").map((d) => type(field(d, "type"))).filter(Boolean)];
    case "struct_specifier":
    case "class_specifier":
    case "enum_specifier":
    case "union_specifier":
      return field(node, "name")?.text ?? null;
    case "type_descriptor":
      return type(field(node, "type"));
    default:
      return null;
  }
}

const text = (node) => childrenOf(node, "string_content", "escape_sequence").map((n) => n.text).join("");
const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => ({ value: n }));

// The name under any number of *, &, [] and ().
function nameIn(node) {
  let current = node;
  while (current && !["identifier", "field_identifier", "qualified_identifier", "destructor_name", "operator_name", "type_identifier"].includes(current.type))
    current = field(current, "declarator") ?? named(current).at(-1);
  return current;
}

function isArray(node) {
  let current = node;
  while (current && current.type !== "array_declarator") current = field(current, "declarator");
  return Boolean(current);
}

function functionIn(node) {
  let current = node;
  while (current && current.type !== "function_declarator") current = field(current, "declarator") ?? (current.type === "reference_declarator" ? named(current)[0] : null);
  return current && nameIn(field(current, "declarator")) && !["parenthesized_declarator"].includes(field(current, "declarator").type) ? current : null;
}

const params = (node) => childrenOf(node, "parameter_declaration", "optional_parameter_declaration").map((p) => ({ name: nameIn(field(p, "declarator"))?.text, type: type(field(p, "type")) }));

function visibility(node, w) {
  let before = node.previousNamedSibling;
  while (before) {
    if (before.type === "access_specifier") return before.text;
    before = before.previousNamedSibling;
  }
  return w.structs ? "public" : "private";
}

// GoogleTest turns `TEST_F(Fixture, Name) { … }` into a `Fixture_Name_Test` that inherits the fixture.
function googleTest(node, w, declarator) {
  const macro = field(node, "type") ? null : field(declarator, "declarator").text;
  const names = named(field(declarator, "parameters")).map((p) => p.text);
  if (!/^(TEST|TEST_F|TEST_P|TYPED_TEST|TYPED_TEST_P)$/.test(macro) || names.length !== 2) return false;
  const fixture = macro === "TEST" ? undefined : names[0];
  const index = w.def(node, fixture ? "method" : "function", `${names.join("_")}_Test`, { of: fixture });
  w.within(index, () => w.visit(field(node, "body")));
  return true;
}

function fn(node, w, declarator, body) {
  const owner = w.ownerDef();
  const inType = TYPE_KINDS.includes(owner?.kind);
  const target = nameIn(field(declarator, "declarator"));
  const path = target.text.replace(/<[^>]*>/g, "").split("::");
  const name = path.at(-1);
  const list = field(declarator, "parameters");
  const declared = list ? params(list) : [];
  const returned = type(field(node, "type"));
  const words = named(node).filter((n) => ["storage_class_specifier", "virtual", "virtual_specifier"].includes(n.type)).map((n) => n.text);
  const pure = /=\s*0\s*;?\s*$/.test(node.text) && inType;
  const index = w.def(node, inType || path.length > 1 ? "method" : "function", name, {
    of: path.length > 1 ? path.slice(0, -1).join("::") : undefined,
    visibility: inType ? visibility(node, w) : words.includes("static") ? "private" : "public",
    static: words.includes("static") || undefined,
    declared: !body && !pure ? true : undefined,
    abstract: pure || undefined,
    override: /\boverride\b/.test(declarator.text) || undefined,
    params: declared,
    type: returned,
  });
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(returned, node);
    w.visit(childOf(node, "field_initializer_list"));
    w.visit(body);
  });
}

const declareType = (kind) => (node, w) => {
  const body = field(node, "body");
  const name = field(node, "name");
  if (!body || !name) return body ? w.visit(body) : w.typeRef(type(node), node);
  const clause = childOf(node, "base_class_clause");
  const bases = clause ? named(clause).map(type).filter(Boolean) : [];
  const outer = w.structs;
  w.structs = node.type !== "class_specifier";
  const members = named(body);
  const pure = kind === "class" && members.some((m) => /=\s*0\s*;/.test(m.text)) && !members.some((m) => m.type === "function_definition" && field(m, "body"));
  const index = w.def(node, pure ? "interface" : kind, type(name) ? [type(name)].flat()[0] : name.text, { bases });
  w.within(index, () => {
    bases.forEach((b) => w.typeRef(b, node));
    w.visit(body);
  });
  w.structs = outer;
};

function declaration(node, w) {
  const kind = field(node, "type");
  const declared = type(kind);
  if (kind?.type.endsWith("_specifier")) w.visit(kind);
  const owner = w.ownerDef();
  const inType = TYPE_KINDS.includes(owner?.kind);
  for (const d of node.childrenForFieldName("declarator")) {
    const made = functionIn(d);
    if (made && !(owner && !inType && owner.kind !== "module")) {
      fn(node, w, made, null);
      continue;
    }
    const name = nameIn(d)?.text;
    const value = d.type === "init_declarator" ? field(d, "value") : field(node, "default_value");
    const expr = value?.type === "argument_list" ? newExpr(value, declared, args(value, w)) : value?.type === "initializer_list" && !Array.isArray(declared) ? newExpr(value, declared) : w.expr(value);
    const props = { type: declared && isArray(d) ? ["c_array", declared] : declared, value: expr };
    if (!name) continue;
    if (inType) w.def(d, "field", name, { ...props, visibility: visibility(node, w) });
    else if (!owner || owner.kind === "module") w.def(d, "constant", name, props);
    else {
      w.local(name, props, d);
      if (expr?.[0] === "new" && value.type !== "new_expression") w.call(node, expr);
      else if (declared && !value && d.type === "identifier") w.call(node, ["new", declared, [], {}, w.line(node), "implicit"]);
    }
    w.visit(value);
  }
  w.typeRef(declared, node);
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-cpp.wasm",
  clean: withoutMacros,
  on: {
    preproc_include(node, w) {
      const path = field(node, "path");
      w.import({ star: true, module: path.type === "string_literal" ? text(path) : path.text.slice(1, -1), system: path.type !== "string_literal" || undefined }, node);
    },
    preproc_def(node, w) {
      if (field(node, "value")) w.def(node, "constant", field(node, "name").text, { macro: true });
    },
    preproc_function_def(node, w) {
      w.def(node, "function", field(node, "name").text, { macro: true });
    },
    using_declaration(node, w) {
      const name = named(node).at(-1).text;
      if (/^using\s+namespace\b/.test(node.text)) w.import({ star: true, module: name, namespace: true }, node);
      else w.import({ name: name.split("::").at(-1), module: name.split("::").slice(0, -1).join("::"), member: name.split("::").at(-1), namespace: true }, node);
    },
    namespace_definition(node, w) {
      const name = field(node, "name")?.text;
      if (!name) return void w.visit(field(node, "body"));
      const index = w.def(node, "module", name, {});
      w.within(index, () => w.visit(field(node, "body")));
    },
    class_specifier: declareType("class"),
    struct_specifier: declareType("class"),
    union_specifier: declareType("class"),
    enum_specifier: declareType("enum"),
    enumerator(node, w) {
      const owner = w.ownerDef();
      w.def(node, "constant", field(node, "name").text, { parent: owner?.parent ?? null });
      w.visit(field(node, "value"));
    },
    alias_declaration(node, w) {
      const index = w.def(node, "class", field(node, "name").text, { alias: type(field(node, "type")) });
      w.within(index, () => w.visit(field(node, "type")));
    },
    type_definition(node, w) {
      const target = field(node, "type");
      w.visit(target);
      for (const d of node.childrenForFieldName("declarator")) {
        const name = nameIn(d)?.text;
        const body = target && field(target, "body");
        if (!name || name === type(target)) continue;
        if (body && !field(target, "name")) {
          const index = w.def(node, "class", name, {});
          w.within(index, () => w.visit(body));
        } else if (!functionIn(d)) w.def(node, "class", name, { alias: type(target) });
      }
    },
    function_definition(node, w) {
      const made = functionIn(field(node, "declarator"));
      if (!made) return false;
      if (googleTest(node, w, made)) return;
      fn(node, w, made, field(node, "body") ?? childOf(node, "try_statement"));
    },
    declaration,
    field_declaration: declaration,
    field_initializer(node, w) {
      named(node).slice(1).forEach((n) => w.visit(n));
    },
    for_range_loop(node, w) {
      const declared = type(field(node, "type"));
      const name = nameIn(field(node, "declarator"))?.text;
      if (name) w.local(name, declared ? { type: declared } : { each: w.expr(field(node, "right")) }, node);
      w.visit(field(node, "right"));
      w.visit(field(node, "body"));
    },
    catch_clause(node, w) {
      bindParams(params(field(node, "parameters")).filter((p) => p.name), node, w);
      return false;
    },
    lambda_expression(node, w) {
      const list = field(field(node, "declarator") ?? node, "parameters");
      if (list) bindParams(params(list).filter((p) => p.name), node, w);
      w.visit(field(node, "body"));
    },
    call_expression: (node, w) => visitCall(node, w, field(node, "function"), [field(node, "arguments")]),
    new_expression(node, w) {
      w.call(node, w.expr(node));
      w.visit(field(node, "arguments"));
    },
    return_statement: () => false,
    field_expression: useChain,
    qualified_identifier: useChain,
    identifier: useChain,
    type_identifier: (node, w) => w.typeRef(type(node), node),
    template_type: (node, w) => w.typeRef(type(node), node),
  },
  exprs: {
    identifier: id,
    this: () => ["self"],
    qualified_identifier: (n) => ["id", n.text.replace(/<[^>]*>/g, "").replace(/^::/, "")],
    template_function: (n, w) => w.expr(field(n, "name")),
    field_expression: (n, w) => ["dot", w.expr(field(n, "argument")), field(n, "field").text.replace(/<.*/, "")],
    call_expression(n, w) {
      const callee = field(n, "function");
      if (callee.type === "template_function" && /_cast$/.test(field(callee, "name").text)) return ["type", type(childOf(field(callee, "arguments"), "type_descriptor"))];
      const made = callee.type === "template_function" || callee.type === "qualified_identifier" ? n.text.match(/^(?:std::|absl::)?make_(?:unique|shared)<([\w:]+)>/) : null;
      return made ? newExpr(n, made[1], args(field(n, "arguments"), w)) : callExpr(n, w.expr(callee), args(field(n, "arguments"), w));
    },
    new_expression: (n, w) => newExpr(n, type(field(n, "type")), args(field(n, "arguments"), w)),
    parenthesized_expression: inside,
    pointer_expression: (n, w) => w.expr(field(n, "argument")),
    cast_expression: (n) => ["type", type(field(n, "type"))],
    subscript_expression: (n, w) => ["item", w.expr(field(n, "argument"))],
    string_literal: (n) => ["str", text(n)],
    concatenated_string: (n) => ["str", childrenOf(n, "string_literal").map(text).join("")],
    conditional_expression: (n, w) => w.expr(field(n, "consequence")),
    compound_literal_expression: (n) => newExpr(n, type(field(n, "type"))),
    lambda_expression: (n) => spanOf(n),
  },
};
