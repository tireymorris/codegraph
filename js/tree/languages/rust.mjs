import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visitCall } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
    case "scoped_type_identifier":
    case "identifier":
    case "scoped_identifier":
      return node.text;
    case "generic_type":
      return [type(field(node, "type")), ...named(field(node, "type_arguments")).map(type).filter(Boolean)];
    case "reference_type":
    case "pointer_type":
      return type(field(node, "type"));
    case "dynamic_type":
    case "abstract_type":
      return type(field(node, "trait"));
    case "bounded_type":
      return type(named(node)[0]);
    case "array_type":
      return ["[]", type(field(node, "element"))].filter(Boolean);
    case "tuple_type":
      return ["tuple", ...named(node).map((n) => type(n) ?? "()")];
    default:
      return null;
  }
}

const text = (node) => childrenOf(node, "string_content", "escape_sequence").map((n) => n.text).join("");
const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => ({ value: n }));
const nameOf = (node) => (node?.type === "identifier" ? node.text : node && ["mut_pattern", "ref_pattern", "reference_pattern"].includes(node.type) ? nameOf(named(node).at(-1)) : null);

// Rust parses macro and attribute arguments as loose tokens, so read calls back out of them.
function tokens(node, w, emit) {
  const list = [];
  for (let i = 0; i < node.childCount; i++) list.push(node.child(i));
  for (let i = 0; i < list.length; i++) {
    const token = list[i];
    if (token.type === "token_tree") {
      tokens(token, w, emit);
      continue;
    }
    if (!["identifier", "self", "type_identifier", "crate", "super"].includes(token.type)) continue;
    let expr = token.type === "self" ? ["self"] : ["id", token.text];
    while (list[i + 1] && (list[i + 1].text === "." || list[i + 1].text === "::") && ["identifier", "type_identifier"].includes(list[i + 2]?.type)) {
      expr = list[i + 1].text === "::" && expr[0] === "id" ? ["id", `${expr[1]}::${list[i + 2].text}`] : ["dot", expr, list[i + 2].text];
      i += 2;
      if (list[i + 1]?.type === "token_tree" && list[i + 1].text.startsWith("(")) {
        expr = ["call", expr, [], {}, w.line(token)];
        emit.call(expr, token);
        tokens(list[i + 1], w, emit);
        i++;
      }
    }
    if (list[i + 1]?.type === "token_tree" && list[i + 1].text.startsWith("(") && expr[0] !== "call") {
      emit.call(["call", expr, [], {}, w.line(token)], token);
      continue;
    }
    if (expr[0] !== "call") emit.ref(expr, token);
  }
}

function attribute(node, w) {
  const inner = named(node)[0];
  const name = named(inner)[0].text;
  const tree = field(inner, "arguments");
  const positional = [];
  const kwargs = {};
  if (tree) {
    const items = named(tree);
    items.forEach((n, i) => {
      if (n.type === "string_literal" && items[i - 1]?.type === "identifier" && tree.text.includes(`${items[i - 1].text} =`)) kwargs[items[i - 1].text] = ["str", text(n)];
      else if (n.type === "string_literal") positional.push(["str", text(n)]);
      else if (n.type === "identifier" && items[i + 1]?.type !== "string_literal") positional.push(id(n));
    });
  }
  return callExpr(node, ["id", name], [positional, kwargs]);
}

function attributes(node, w) {
  const found = [];
  let before = node.previousNamedSibling;
  while (before && ["attribute_item", "line_comment", "block_comment"].includes(before.type)) {
    if (before.type === "attribute_item") found.unshift(attribute(before, w));
    before = before.previousNamedSibling;
  }
  return found;
}

const visibility = (node) => (childOf(node, "visibility_modifier") ? "public" : "private");
const params = (node) => childrenOf(node, "parameter").map((p) => ({ name: nameOf(field(p, "pattern")) ?? field(p, "pattern").text, type: type(field(p, "type")), pattern: field(p, "pattern").type.endsWith("pattern") ? named(field(p, "pattern")).map((n) => n.text) : undefined }));

function use(node, prefix, w) {
  if (!node) return;
  const join = (path) => [prefix, path].filter(Boolean).join("::");
  const single = (path, name) => {
    const cut = path.lastIndexOf("::");
    w.import({ name: name ?? path.slice(cut + (cut < 0 ? 1 : 2)), module: cut < 0 ? "" : path.slice(0, cut), member: path.slice(cut + (cut < 0 ? 1 : 2)) }, node);
  };
  switch (node.type) {
    case "scoped_use_list":
      return use(field(node, "list"), join(field(node, "path")?.text), w);
    case "use_list":
      return named(node).forEach((n) => use(n, prefix, w));
    case "use_as_clause":
      return single(join(field(node, "path").text), field(node, "alias").text);
    case "use_wildcard":
      return w.import({ star: true, module: join(named(node)[0]?.text) }, node);
    case "self":
      return single(prefix);
    default:
      return single(join(node.text));
  }
}

function fn(node, w) {
  const owner = w.ownerDef();
  const list = field(node, "parameters");
  const declared = params(list);
  const target = w.implOf;
  const method = Boolean(target) || TYPE_KINDS.includes(owner?.kind);
  const returned = type(field(node, "return_type"));
  const body = field(node, "body");
  const index = w.def(node, method ? "method" : "function", field(node, "name").text, {
    of: target,
    visibility: w.traitImpl || owner?.kind === "interface" ? "public" : visibility(node),
    decorators: attributes(node, w),
    static: method && !childOf(list, "self_parameter") ? true : undefined,
    override: w.traitImpl ? true : undefined,
    abstract: owner?.kind === "interface" && !body ? true : undefined,
    params: declared,
    type: returned,
  });
  const outer = [w.implOf, w.traitImpl];
  [w.implOf, w.traitImpl] = [null, null];
  w.within(index, () => {
    declared.forEach((p) => {
      w.typeRef(p.type, node);
      const inner = Array.isArray(p.type) ? p.type[1] : null;
      p.pattern?.forEach((n) => /^\w+$/.test(n) && w.local(n, { type: inner }, node));
    });
    w.typeRef(returned, node);
    w.visit(body);
  });
  [w.implOf, w.traitImpl] = outer;
}

function record(kind) {
  return (node, w) => {
    const index = w.def(node, kind, field(node, "name").text, { visibility: visibility(node), decorators: attributes(node, w) });
    w.within(index, () => {
      const body = field(node, "body");
      if (!body) return;
      for (const f of childrenOf(body, "field_declaration")) {
        w.def(f, "field", field(f, "name").text, { type: type(field(f, "type")), visibility: visibility(f), decorators: attributes(f, w) });
        w.typeRef(type(field(f, "type")), f);
      }
      for (const [i, t] of body.childrenForFieldName("type").entries()) {
        w.def(t, "field", String(i), { type: type(t) });
        w.typeRef(type(t), t);
      }
      for (const v of childrenOf(body, "enum_variant")) {
        w.def(v, "field", field(v, "name").text, { type: field(node, "name").text, static: true });
        const held = field(v, "body");
        if (held) w.children(held);
      }
    });
  };
}

function bind(pattern, props, w, node) {
  if (!pattern) return;
  const name = nameOf(pattern);
  if (name) return name !== "_" && w.local(name, props, node);
  if (pattern.type === "tuple_pattern") return named(pattern).forEach((p, i) => bind(p, { ...props, part: i }, w, node));
  if (pattern.type === "tuple_struct_pattern") {
    const [ctor, ...held] = named(pattern);
    if (["Some", "Ok", "Err"].includes(ctor.text)) held.forEach((p) => bind(p, ctor.text === "Err" ? {} : { value: ["try", props.value] }, w, node));
    else {
      w.ref(id(ctor), ctor);
      held.forEach((p) => bind(p, {}, w, node));
    }
  }
}

export default {
  // Actix writes a whole app's routes as one chain of calls.
  depth: 200,
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-rust.wasm",
  on: {
    use_declaration: (node, w) => use(field(node, "argument"), "", w),
    mod_item(node, w) {
      const body = field(node, "body");
      if (!body) return;
      const index = w.def(node, "module", field(node, "name").text, {});
      w.within(index, () => w.visit(body));
    },
    struct_item: record("class"),
    union_item: record("class"),
    enum_item: record("enum"),
    type_item(node, w) {
      const index = w.def(node, "class", field(node, "name").text, { alias: type(field(node, "type")), visibility: visibility(node) });
      w.within(index, () => w.typeRef(type(field(node, "type")), node));
    },
    associated_type: () => {},
    trait_item(node, w) {
      const bounds = field(node, "bounds");
      const index = w.def(node, "interface", field(node, "name").text, { visibility: visibility(node), bases: bounds ? named(bounds).map(type).filter(Boolean) : [], decorators: attributes(node, w) });
      w.within(index, () => w.visit(field(node, "body")));
    },
    impl_item(node, w) {
      const target = type(field(node, "type"));
      const trait = type(field(node, "trait"));
      const outer = [w.implOf, w.traitImpl];
      [w.implOf, w.traitImpl] = [target, trait];
      if (trait && target) (w.facts.meta.impls ||= []).push([Array.isArray(target) ? target[0] : target, trait, w.line(node), w.owner]);
      w.typeRef(trait, node);
      w.visit(field(node, "body"));
      [w.implOf, w.traitImpl] = outer;
    },
    function_item: fn,
    function_signature_item: fn,
    const_item: constant,
    static_item: constant,
    let_declaration(node, w) {
      const value = field(node, "value");
      const declared = type(field(node, "type"));
      bind(field(node, "pattern"), { type: declared, value: w.expr(value) }, w, node);
      w.typeRef(declared, node);
      w.visit(value);
      w.visit(field(node, "alternative"));
    },
    let_condition(node, w) {
      bind(field(node, "pattern"), { value: w.expr(field(node, "value")) }, w, node);
      w.visit(field(node, "value"));
    },
    match_expression(node, w) {
      const value = w.expr(field(node, "value"));
      w.visit(field(node, "value"));
      for (const arm of childrenOf(field(node, "body"), "match_arm")) {
        const pattern = field(arm, "pattern");
        bind(named(pattern)[0], { value }, w, arm);
        w.visit(field(arm, "value"));
      }
    },
    for_expression(node, w) {
      bind(field(node, "pattern"), { each: w.expr(field(node, "value")) }, w, node);
      w.visit(field(node, "value"));
      w.visit(field(node, "body"));
    },
    closure_expression(node, w) {
      const list = named(field(node, "parameters")).map((p) => (p.type === "parameter" ? { name: nameOf(field(p, "pattern")), type: type(field(p, "type")) } : { name: nameOf(p) }));
      bindParams(list.filter((p) => p.name), node, w);
      const outer = w.over;
      w.over = null;
      w.visit(field(node, "body"));
      w.over = outer;
    },
    call_expression: (node, w) => visitCall(node, w, field(node, "function"), [field(node, "arguments")]),
    macro_invocation(node, w) {
      w.call(node, w.expr(node));
      const tree = childOf(node, "token_tree");
      if (tree) tokens(tree, w, { call: (expr, at) => w.call(at, expr), ref: (expr, at) => w.ref(expr, at) });
    },
    macro_definition(node, w) {
      w.def(node, "function", `${field(node, "name").text}!`, { visibility: "public", macro: true });
    },
    struct_expression(node, w) {
      w.call(node, w.expr(node));
      w.visit(field(node, "body"));
    },
    field_initializer: (node, w) => w.visit(field(node, "value")),
    shorthand_field_initializer: (node, w) => w.visit(named(node)[0]),
    attribute_item: () => {},
    inner_attribute_item: () => {},
    field_expression: useChain,
    identifier: useChain,
    scoped_identifier: useChain,
    type_identifier: (node, w) => w.typeRef(type(node), node),
    scoped_type_identifier: (node, w) => w.typeRef(type(node), node),
  },
  exprs: {
    identifier: id,
    self: () => ["self"],
    scoped_identifier: (n) => id(n),
    generic_function(n, w) {
      const fn = w.expr(field(n, "function"));
      return fn && [...fn, named(field(n, "type_arguments")).map(type)];
    },
    field_expression: (n, w) => ["dot", w.expr(field(n, "value")), field(n, "field").text],
    call_expression: (n, w) => callExpr(n, w.expr(field(n, "function")), args(field(n, "arguments"), w)),
    macro_invocation: (n) => callExpr(n, ["id", `${field(n, "macro").text}!`]),
    struct_expression: (n) => newExpr(n, type(field(n, "name"))),
    try_expression: (n, w) => ["try", w.expr(named(n)[0])],
    await_expression: inside,
    reference_expression: (n, w) => w.expr(field(n, "value")),
    parenthesized_expression: inside,
    unary_expression: inside,
    type_cast_expression: (n) => ["type", type(field(n, "type"))],
    index_expression: (n, w) => ["item", w.expr(named(n)[0])],
    array_expression: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    tuple_expression: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    string_literal: (n) => ["str", text(n)],
    raw_string_literal: (n) => ["str", text(n)],
    closure_expression: (n) => spanOf(n),
  },
};

function constant(node, w) {
  const props = { type: type(field(node, "type")), value: w.expr(field(node, "value")), visibility: visibility(node) };
  const owner = w.ownerDef();
  if (w.implOf || TYPE_KINDS.includes(owner?.kind)) w.def(node, "field", field(node, "name").text, { ...props, of: w.implOf, static: true });
  else if (owner?.kind === "function" || owner?.kind === "method") w.local(field(node, "name").text, props, node);
  else w.def(node, "constant", field(node, "name").text, props);
  w.typeRef(props.type, node);
  w.visit(field(node, "value"));
}
