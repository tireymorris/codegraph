import { plainSwift } from "../clean.mjs";
import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, spanOf, useChain, visibilityIn } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];
const TYPES = ["user_type", "optional_type", "array_type", "dictionary_type", "tuple_type", "opaque_type", "existential_type", "protocol_composition_type", "function_type"];

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
      return node.text;
    case "user_type": {
      const names = childrenOf(node, "type_identifier").map((n) => n.text).join(".");
      const args = childOf(node, "type_arguments");
      return args ? [names, ...named(args).map(type).filter(Boolean)] : names;
    }
    case "optional_type":
      return type(field(node, "wrapped") ?? named(node)[0]);
    case "array_type":
      return ["[]", type(named(node)[0])].filter(Boolean);
    case "dictionary_type":
      return ["map", ...named(node).map(type)].filter(Boolean);
    case "opaque_type":
    case "existential_type":
    case "protocol_composition_type":
      return type(named(node)[0]);
    default:
      return null;
  }
}

const typeIn = (node) => type(node && childOf(node, ...TYPES));
const text = (node) => named(node).map((n) => (/text|content/.test(n.type) ? n.text : "*")).join("");

// The grammar reads `items[0]` as a call whose arguments are in square brackets.
const subscripted = (suffix) => suffix?.text.startsWith("[");

function args(suffix, w) {
  const list = suffix && childOf(suffix, "value_arguments");
  const lambdas = suffix ? childrenOf(suffix, "lambda_literal") : [];
  const [positional, kwargs] = argumentsOf(list ? childrenOf(list, "value_argument") : [], w, (n) => ({ name: field(n, "name")?.text, value: field(n, "value") }));
  return [[...positional, ...lambdas.map((l) => spanOf(l))], kwargs];
}

// `@Field(key: "total")` puts labels and values side by side.
const labelled = (node, w) => Object.fromEntries(childrenOf(node, "simple_identifier").filter((n) => n.nextSibling?.text === ":").map((n) => [n.text, w.expr(n.nextNamedSibling)]));

function mods(node, w) {
  const list = childOf(node, "modifiers");
  const words = (list?.text ?? "").split(/\s+/);
  return {
    decorators: list ? childrenOf(list, "attribute").map((a) => ["call", ["id", typeIn(a) ?? "attribute"], [], labelled(a, w), w.line(a)]) : [],
    visibility: words.includes("fileprivate") ? "private" : words.includes("open") ? "public" : visibilityIn(words, "internal"),
    static: words.includes("static") || words.includes("class") || undefined,
    override: words.includes("override") || undefined,
  };
}

function params(node) {
  return childrenOf(node, "parameter").map((p) => {
    const names = p.childrenForFieldName("name");
    return { name: names[0]?.text, type: names.slice(1).map(type).find(Boolean) ?? typeIn(p) };
  });
}

function declareType(node, w) {
  const word = node.text.slice(childOf(node, "modifiers")?.text.length ?? 0).trimStart().match(/^(?:indirect\s+)?(\w+)/)?.[1];
  const bases = childrenOf(node, "inheritance_specifier").map((i) => type(field(i, "inherits_from"))).filter(Boolean);
  const nameNode = field(node, "name");
  if (word === "extension") {
    const target = type(nameNode);
    (w.facts.meta.impls ||= []).push(...bases.map((base) => [Array.isArray(target) ? target[0] : target, base, w.line(node), w.owner]));
    const outer = w.implOf;
    w.implOf = target;
    w.visit(field(node, "body"));
    w.implOf = outer;
    return;
  }
  const outer = w.implOf;
  w.implOf = null;
  const index = w.def(node, word === "enum" ? "enum" : "class", nameNode.text, { ...mods(node, w), bases });
  w.within(index, () => {
    bases.forEach((b) => w.typeRef(b, node));
    w.visit(field(node, "body"));
  });
  w.implOf = outer;
}

function fn(node, w, name = field(node, "name").text, returned = null) {
  const declared = params(node);
  const owner = w.ownerDef();
  const body = field(node, "body");
  const method = Boolean(w.implOf) || TYPE_KINDS.includes(owner?.kind);
  const index = w.def(node, method ? "method" : "function", name, { ...mods(node, w), of: w.implOf, abstract: owner?.kind === "interface" && !body ? true : undefined, params: declared, type: returned });
  const outer = w.implOf;
  w.implOf = null;
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(returned, node);
    w.visit(body);
  });
  w.implOf = outer;
}

const functionType = (node) => type(node.childrenForFieldName("name").slice(1).find((n) => TYPES.includes(n.type)) ?? childOf(node, ...TYPES));

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-swift.wasm",
  clean: plainSwift,
  on: {
    import_declaration(node, w) {
      w.import({ name: named(node).at(-1).text, module: named(node).at(-1).text }, node);
    },
    class_declaration: declareType,
    protocol_declaration(node, w) {
      const bases = childrenOf(node, "inheritance_specifier").map((i) => type(field(i, "inherits_from"))).filter(Boolean);
      const index = w.def(node, "interface", field(node, "name").text, { ...mods(node, w), bases });
      w.within(index, () => w.visit(field(node, "body")));
    },
    protocol_function_declaration: (node, w) => fn(node, w, field(node, "name").text, functionType(node)),
    protocol_property_declaration(node, w) {
      const name = field(node, "name");
      if (name) w.def(node, "field", field(name, "bound_identifier")?.text ?? name.text, { type: typeIn(childOf(node, "type_annotation")) });
    },
    function_declaration: (node, w) => fn(node, w, field(node, "name").text, functionType(node)),
    init_declaration: (node, w) => fn(node, w, "init"),
    enum_entry(node, w) {
      for (const n of node.childrenForFieldName("name")) w.def(n, "field", n.text, { type: w.ownerDef()?.name, static: true });
      w.visit(field(node, "data_contents"));
    },
    property_declaration(node, w) {
      const declared = typeIn(childOf(node, "type_annotation")) ?? childOf(node, "modifiers")?.text.match(/@\w+\(([\w.]+)\.self\)/)?.[1] ?? null;
      const value = field(node, "value");
      const computed = field(node, "computed_value");
      const owner = w.ownerDef();
      for (const pattern of node.childrenForFieldName("name")) {
        const name = field(pattern, "bound_identifier")?.text;
        if (!name) continue;
        const props = { type: declared, value: w.expr(value) };
        if (w.implOf || TYPE_KINDS.includes(owner?.kind)) {
          const index = w.def(node, "field", name, { ...mods(node, w), ...props, of: w.implOf });
          if (computed) w.within(index, () => w.visit(computed));
        } else if (!owner) w.def(node, "constant", name, { ...mods(node, w), ...props });
        else w.local(name, props, node);
      }
      w.typeRef(declared, node);
      w.visit(value);
    },
    for_statement(node, w) {
      const name = field(field(node, "item") ?? node, "bound_identifier")?.text;
      if (name) w.local(name, { each: w.expr(field(node, "collection")) }, node);
      named(node).filter((n) => n.type !== "pattern").forEach((n) => w.visit(n));
    },
    if_statement: bindConditions,
    guard_statement: bindConditions,
    switch_pattern: bindPattern,
    call_expression(node, w) {
      const [callee, suffix] = named(node);
      if (subscripted(suffix)) {
        if (callee.type === "navigation_expression") w.ref(w.expr(callee), node);
        return false;
      }
      const expr = w.expr(node);
      w.call(node, expr);
      if (callee.type === "navigation_expression") w.visit(field(callee, "target"));
      else if (callee.type !== "simple_identifier") w.visit(callee);
      const outer = w.over;
      w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
      w.visit(suffix);
      w.over = outer;
    },
    value_argument: (node, w) => w.visit(field(node, "value")),
    lambda_literal(node, w) {
      const signature = field(node, "type");
      const list = signature ? named(signature).flatMap((n) => (n.type === "lambda_function_type_parameters" ? childrenOf(n, "lambda_parameter") : [])) : [];
      bindParams(list.length ? list.map((p) => ({ name: field(p, "name")?.text ?? named(p)[0]?.text, type: typeIn(p) })) : [{ name: "$0" }], node, w);
      const outer = w.over;
      w.over = null;
      named(node).filter((n) => n.id !== signature?.id).forEach((n) => w.visit(n));
      w.over = outer;
    },
    assignment(node, w) {
      w.visit(field(node, "target"));
      w.visit(field(node, "result"));
    },
    directly_assignable_expression: (node, w) => w.visit(named(node)[0]),
    navigation_expression: useChain,
    simple_identifier: useChain,
    user_type: (node, w) => w.typeRef(type(node), node),
    type_identifier: (node, w) => w.typeRef(node.text, node),
    attribute: () => {},
  },
  exprs: {
    simple_identifier: id,
    self_expression: () => ["self"],
    super_expression: () => ["super"],
    navigation_expression: (n, w) => ["dot", w.expr(field(n, "target")), field(field(n, "suffix"), "suffix")?.text],
    call_expression(n, w) {
      const [callee, suffix] = named(n);
      if (subscripted(suffix)) return ["item", w.expr(callee)];
      return suffix && childOf(suffix, "value_arguments", "lambda_literal") ? callExpr(n, w.expr(callee), args(suffix, w)) : null;
    },
    user_type: (n) => ["type", type(n)],
    try_expression: (n, w) => w.expr(named(n).at(-1)),
    await_expression: (n, w) => w.expr(named(n).at(-1)),
    postfix_expression: inside,
    optional_chaining_expression: inside,
    tuple_expression: (n, w) => (named(n).length === 1 ? w.expr(named(n)[0]) : null),
    as_expression: (n) => ["type", typeIn(n)],
    ternary_expression: (n, w) => w.expr(field(n, "if_true")) ?? w.expr(field(n, "if_false")),
    nil_coalescing_expression: (n, w) => w.expr(named(n)[0]),
    line_string_literal: (n) => ["str", text(n)],
    multi_line_string_literal: (n) => ["str", text(n)],
    array_literal: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    lambda_literal: (n) => spanOf(n),
  },
};

// `if let order = find()` binds what the optional holds, and `if let order` unwraps the outer one.
function bindConditions(node, w) {
  for (let i = 0; i < node.childCount; i++) {
    const [name, equals, value] = [node.child(i), node.child(i + 1), node.child(i + 2)];
    if (name.type === "simple_identifier" && node.child(i - 1)?.type === "value_binding_pattern") w.local(name.text, { value: w.expr(equals?.text === "=" ? value : name) }, name);
  }
  return false;
}

// `case let .remote(_, filter)` hides whatever else `filter` means.
function bindPattern(node, w) {
  if (/\blet\b|\bvar\b/.test(node.text)) for (const name of node.descendantsOfType("simple_identifier")) if (!/\.$/.test(node.text.slice(0, name.startIndex - node.startIndex))) w.local(name.text, {}, name);
}
