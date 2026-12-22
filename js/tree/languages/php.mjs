import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visibilityIn } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];
const BUILTIN = new Set(["string", "int", "float", "bool", "array", "mixed", "void", "null", "callable", "iterable", "object", "never", "false", "true"]);

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "named_type":
      return node.text;
    case "name":
    case "qualified_name":
    case "relative_scope":
      return node.text;
    case "optional_type":
      return type(named(node)[0]);
    case "union_type":
    case "intersection_type":
      return named(node).map(type).find((t) => t && !BUILTIN.has(t)) ?? null;
    default:
      return null;
  }
}

// PHP writes what an array holds only in doc comments: `@param Order[] $orders`, `@return Collection<Order>`.
function docType(source) {
  const names = source.split("|").filter((t) => !BUILTIN.has(t.replace(/^\?/, "")));
  const text = (names.find((t) => /\[\]|</.test(t)) ?? names[0])?.replace(/^\?/, "");
  if (!text) return null;
  if (text.endsWith("[]")) return ["array", text.slice(0, -2)];
  const generic = text.match(/^([\w\\]+)<(?:.*,\s*)?([\w\\]+)>$/);
  if (generic) return [generic[1], generic[2]];
  return /^[\w\\]+$/.test(text) ? text : null;
}

function docs(node) {
  const comment = node.previousNamedSibling;
  const found = { params: {}, returns: null, variable: null };
  if (comment?.type !== "comment" || !comment.text.startsWith("/**")) return found;
  for (const [, tag, kind, name] of comment.text.matchAll(/@(param|return|var)\s+([^\s*]+(?:<[^>]*>)?)\s*(?:\$(\w+))?/g)) {
    if (tag === "param") found.params[name] = docType(kind);
    else if (tag === "return") found.returns = docType(kind);
    else found.variable = docType(kind);
  }
  return found;
}

const variable = (node) => named(node)[0]?.text;
const text = (node) => named(node).map((n) => (/content|escape/.test(n.type) ? n.text : "*")).join("");
const args = (node, w) =>
  argumentsOf(node ? childrenOf(node, "argument") : [], w, (n) => {
    const name = field(n, "name");
    return { name: name?.text, value: named(n).at(-1) };
  });

const attributes = (node, w) => {
  const list = field(node, "attributes");
  return list ? childrenOf(list, "attribute_group").flatMap((g) => childrenOf(g, "attribute")).map((a) => callExpr(a, ["id", named(a)[0].text], args(field(a, "parameters"), w))) : [];
};

function mods(node, w) {
  const words = named(node).filter((n) => /modifier$/.test(n.type)).map((n) => n.text);
  if (field(node, "attributes")) w.visit(field(node, "attributes"));
  return { decorators: attributes(node, w), visibility: visibilityIn(words, "public"), static: words.includes("static") || undefined, abstract: words.includes("abstract") || undefined };
}

const params = (node, w, doc = { params: {} }) =>
  named(node)
    .filter((p) => /parameter$/.test(p.type))
    .map((p) => {
      const name = variable(field(p, "name"));
      const declared = type(field(p, "type"));
      return { name, type: declared && !BUILTIN.has(declared) && !Array.isArray(doc.params[name]) ? declared : (doc.params[name] ?? declared), promoted: p.type === "property_promotion_parameter" || undefined };
    });

const declareType = (kind) => (node, w) => {
  const supers = childrenOf(node, "base_clause", "class_interface_clause").flatMap(named);
  const body = field(node, "body");
  const traits = body ? childrenOf(body, "use_declaration").flatMap((u) => childrenOf(u, "name", "qualified_name")) : [];
  const index = w.def(node, kind, field(node, "name").text, { ...mods(node, w), bases: [...traits, ...supers].map(type).filter(Boolean) });
  w.within(index, () => {
    [...supers, ...traits].forEach((n) => w.typeRef(type(n), n));
    w.visit(body);
  });
};

function method(node, w) {
  const doc = docs(node);
  const inType = TYPE_KINDS.includes(w.ownerDef()?.kind);
  const info = mods(node, w);
  const declared = params(field(node, "parameters"), w, doc);
  const written = type(field(node, "return_type"));
  const returned = written && !BUILTIN.has(written) && !Array.isArray(doc.returns) ? written : (doc.returns ?? written);
  const body = field(node, "body");
  const owner = w.owner;
  const index = w.def(node, inType ? "method" : "function", field(node, "name").text, {
    ...info,
    abstract: info.abstract || (w.ownerDef()?.kind === "interface" && !body) || undefined,
    params: declared,
    type: returned,
  });
  for (const p of declared) if (p.promoted) w.def(node, "field", p.name, { parent: owner, type: p.type });
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(returned, node);
    w.visit(body);
  });
}

function closure(node, w) {
  bindParams(params(field(node, "parameters"), w), node, w);
  params(field(node, "parameters"), w).forEach((p) => w.typeRef(p.type, node));
  const outer = w.over;
  w.over = null;
  w.visit(field(node, "body"));
  w.over = outer;
}

function invoke(node, w) {
  const expr = w.expr(node);
  w.call(node, expr);
  const on = field(node, "object") ?? field(node, "scope");
  if (on) on.type === "name" || on.type === "qualified_name" ? w.typeRef(type(on), on) : w.visit(on);
  const outer = w.over;
  w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
  w.visit(field(node, "arguments"));
  w.over = outer;
}

const scoped = (node, w) => (["name", "qualified_name"].includes(node?.type) ? ["id", node.text] : w.expr(node));

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-php.wasm",
  on: {
    namespace_definition(node, w) {
      const name = field(node, "name");
      if (name) w.facts.module = name.text;
      w.visit(field(node, "body"));
    },
    namespace_use_declaration(node, w) {
      const group = field(node, "body");
      const prefix = group ? `${childOf(node, "namespace_name").text}\\` : "";
      for (const clause of childrenOf(group ?? node, "namespace_use_clause")) {
        const path = `${prefix}${named(clause)[0].text}`.replace(/^\\/, "");
        const cut = path.lastIndexOf("\\");
        w.import({ name: field(clause, "alias")?.text ?? path.slice(cut + 1), module: path.slice(0, Math.max(cut, 0)), member: path.slice(cut + 1) }, clause);
      }
    },
    class_declaration: declareType("class"),
    trait_declaration: declareType("class"),
    interface_declaration: declareType("interface"),
    enum_declaration: declareType("enum"),
    enum_case(node, w) {
      w.def(node, "field", field(node, "name").text, { type: w.ownerDef()?.name, static: true, value: w.expr(field(node, "value")) });
    },
    use_declaration: () => {},
    method_declaration: method,
    function_definition: method,
    property_declaration(node, w) {
      const doc = docs(node);
      const written = type(field(node, "type"));
      for (const p of childrenOf(node, "property_element"))
        w.def(node, "field", variable(field(p, "name")), { ...mods(node, w), type: written && !BUILTIN.has(written) ? written : (doc.variable ?? written), value: w.expr(field(p, "default_value")) });
      w.typeRef(written, node);
      childrenOf(node, "property_element").forEach((p) => field(p, "default_value") && w.visit(field(p, "default_value")));
    },
    const_declaration(node, w) {
      const owner = TYPE_KINDS.includes(w.ownerDef()?.kind);
      for (const c of childrenOf(node, "const_element")) {
        w.def(node, owner ? "field" : "constant", named(c)[0].text, { static: owner || undefined, value: w.expr(named(c)[1]) });
        w.visit(named(c)[1]);
      }
    },
    assignment_expression(node, w) {
      const left = field(node, "left");
      const right = field(node, "right");
      const doc = node.parent?.type === "expression_statement" ? docs(node.parent).variable : null;
      if (left.type === "variable_name") w.local(variable(left), doc ? { type: doc } : { value: w.expr(right) }, node);
      else w.visit(left);
      w.visit(right);
    },
    foreach_statement(node, w) {
      const parts = named(node);
      const over = parts[0];
      const target = parts[1]?.type === "pair" ? named(parts[1])[1] : parts[1];
      if (target?.type === "variable_name") w.local(variable(target), { each: w.expr(over) }, node);
      w.visit(over);
      w.visit(field(node, "body"));
    },
    catch_clause(node, w) {
      const list = field(node, "type");
      if (field(node, "name")) w.local(variable(field(node, "name")), { type: list ? type(named(list)[0]) : null }, node);
      if (list) named(list).forEach((t) => w.typeRef(type(t), t));
      w.visit(field(node, "body"));
    },
    anonymous_function: closure,
    anonymous_function_creation_expression: closure,
    arrow_function: closure,
    member_call_expression: invoke,
    nullsafe_member_call_expression: invoke,
    scoped_call_expression: invoke,
    function_call_expression: invoke,
    object_creation_expression(node, w) {
      const made = w.expr(node);
      if (made) w.call(node, made);
      w.visit(childOf(node, "arguments"));
      const body = childOf(node, "declaration_list") ?? childOf(node, "anonymous_class");
      if (body) {
        const bases = childrenOf(body, "base_clause", "class_interface_clause").flatMap(named).map(type);
        const index = w.def(node, "class", `anonymous@${w.line(node)}`, { bases: bases.filter(Boolean), anonymous: true });
        w.within(index, () => w.visit(field(body, "body") ?? body));
      }
    },
    argument: (node, w) => w.visit(named(node).at(-1)),
    class_constant_access_expression(node, w) {
      const [on, name] = named(node);
      if (["name", "qualified_name", "relative_scope"].includes(on.type) && name.text === "class") w.typeRef(type(on), node);
      else w.ref(w.expr(node), node);
    },
    named_type: (node, w) => w.typeRef(type(node), node),
    attribute(node, w) {
      w.visit(field(node, "parameters"));
    },
    return_statement(node, w) {
      w.returns(w.expr(named(node)[0]));
      return false;
    },
    member_access_expression: useChain,
    nullsafe_member_access_expression: useChain,
    scoped_property_access_expression: useChain,
    name: () => {},
    variable_name: () => {},
  },
  exprs: {
    variable_name: (n) => (variable(n) === "this" ? ["self"] : ["id", variable(n)]),
    name: id,
    qualified_name: id,
    relative_scope: (n) => (n.text === "parent" ? ["super"] : ["self"]),
    member_access_expression: (n, w) => ["dot", w.expr(field(n, "object")), field(n, "name").text],
    nullsafe_member_access_expression: (n, w) => ["dot", w.expr(field(n, "object")), field(n, "name").text],
    scoped_property_access_expression: (n, w) => ["dot", scoped(field(n, "scope"), w), variable(field(n, "name"))],
    class_constant_access_expression(n, w) {
      const [on, name] = named(n);
      return name.text === "class" ? (on.type === "relative_scope" ? ["self"] : ["type", type(on)]) : ["dot", scoped(on, w), name.text];
    },
    member_call_expression: (n, w) => callExpr(n, ["dot", w.expr(field(n, "object")), field(n, "name").text], args(field(n, "arguments"), w)),
    nullsafe_member_call_expression: (n, w) => callExpr(n, ["dot", w.expr(field(n, "object")), field(n, "name").text], args(field(n, "arguments"), w)),
    scoped_call_expression: (n, w) => callExpr(n, ["dot", scoped(field(n, "scope"), w), field(n, "name").text], args(field(n, "arguments"), w)),
    function_call_expression: (n, w) => callExpr(n, scoped(field(n, "function"), w), args(field(n, "arguments"), w)),
    object_creation_expression(n, w) {
      const made = named(n)[0];
      return made && type(made) ? newExpr(n, made.text === "static" || made.text === "self" ? "self" : type(made), args(childOf(n, "arguments"), w)) : null;
    },
    parenthesized_expression: inside,
    clone_expression: inside,
    assignment_expression: (n, w) => w.expr(field(n, "right")),
    subscript_expression: (n, w) => ["item", w.expr(named(n)[0])],
    string: (n) => ["str", text(n)],
    encapsed_string: (n) => ["str", text(n)],
    array_creation_expression(n, w) {
      const items = childrenOf(n, "array_element_initializer").map(named);
      return items.some((i) => i.length > 1) ? ["map", items.map((i) => (i.length > 1 ? [w.expr(i[0]), w.expr(i[1])] : [null, w.expr(i[0])]))] : ["list", items.map((i) => w.expr(i[0]))];
    },
    binary_expression: (n, w) => (field(n, "operator")?.text === "??" ? w.expr(field(n, "left")) : field(n, "operator")?.text === "." ? ["join", [w.expr(field(n, "left")), w.expr(field(n, "right"))]] : null),
    conditional_expression: (n, w) => w.expr(field(n, "body")) ?? w.expr(field(n, "alternative")),
    anonymous_function: (n) => spanOf(n),
    anonymous_function_creation_expression: (n) => spanOf(n),
    arrow_function: (n) => spanOf(n),
  },
};
