import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, useChain, visibilityIn } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_identifier":
    case "identifier":
    case "stable_type_identifier":
      return node.text;
    case "generic_type":
      return [type(field(node, "type")), ...named(field(node, "type_arguments")).map(type).filter(Boolean)];
    case "compound_type":
    case "annotated_type":
    case "singleton_type":
      return type(named(node)[0]);
    default:
      return null;
  }
}

const args = (node, w) => argumentsOf(node ? named(node) : [], w, (n) => (n.type === "assignment_expression" ? { name: field(n, "left").text, value: field(n, "right") } : { value: n }));

function mods(node, w) {
  const words = childrenOf(node, "modifiers").flatMap((m) => m.text.split(/\s+/));
  const marks = childrenOf(node, "annotation");
  return {
    decorators: marks.map((a) => callExpr(a, ["id", field(a, "name").text], args(field(a, "arguments"), w))),
    visibility: words.some((x) => x.startsWith("private")) ? "private" : visibilityIn(words, "public"),
    abstract: words.includes("abstract") || undefined,
    override: words.includes("override") || undefined,
  };
}

const usesPlaceholder = (node) => /(^|[^\w])_([^\w]|$)/.test(node?.text ?? "");

const params = (node) => node.childrenForFieldName("parameters").flatMap((list) => childrenOf(list, "parameter")).map((p) => ({ name: field(p, "name").text, type: type(field(p, "type")) }));

// `self: Orders & Users =>` promises that whatever this is mixed into has them.
function promised(node) {
  if (node.type === "infix_type") return ["left", "right"].flatMap((side) => promised(field(node, side)));
  if (node.type === "compound_type") return named(node).flatMap(promised);
  return [type(node)].filter(Boolean);
}

const declareType = (kind) => (node, w) => {
  const extended = field(node, "extend");
  const supers = extended ? extended.childrenForFieldName("type") : [];
  const body = field(node, "body");
  const selfTypes = body ? childrenOf(body, "self_type").flatMap((s) => named(s).slice(1).flatMap(promised)) : [];
  const index = w.def(node, kind, field(node, "name").text, { ...mods(node, w), bases: supers.map(type).filter(Boolean), promised: selfTypes });
  w.within(index, () => {
    for (const list of node.childrenForFieldName("class_parameters"))
      for (const p of childrenOf(list, "class_parameter")) {
        w.def(p, "field", field(p, "name").text, { type: type(field(p, "type")) });
        w.typeRef(type(field(p, "type")), p);
      }
    supers.forEach((s) => w.typeRef(type(s), s));
    if (extended) childrenOf(extended, "arguments").forEach((a) => w.visit(a));
    w.visit(body);
  });
};

function fn(node, w) {
  const declared = params(node);
  const inType = TYPE_KINDS.includes(w.ownerDef()?.kind);
  const returned = type(field(node, "return_type"));
  const body = field(node, "body");
  const info = mods(node, w);
  const tail = body?.type === "block" ? named(body).at(-1) : body;
  const index = w.def(node, inType ? "method" : "function", field(node, "name").text, { ...info, abstract: !body || undefined, params: declared, type: returned, returns: returned ? undefined : [w.expr(tail)].filter(Boolean) });
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, node));
    w.typeRef(returned, node);
    w.visit(body);
  });
}

function value(node, w) {
  const pattern = field(node, "pattern") ?? field(node, "name");
  const props = { type: type(field(node, "type")), value: w.expr(field(node, "value")) };
  const owner = w.ownerDef();
  if (pattern?.type === "identifier") {
    if (!owner) w.def(node, "constant", pattern.text, { ...mods(node, w), ...props });
    else if (TYPE_KINDS.includes(owner.kind)) w.def(node, "field", pattern.text, { ...mods(node, w), ...props });
    else w.local(pattern.text, props, node);
  } else if (pattern?.type === "tuple_pattern") named(pattern).forEach((p, i) => p.type === "identifier" && w.local(p.text, { ...props, part: i }, node));
  w.typeRef(props.type, node);
  w.visit(field(node, "value"));
}

export default {
  grammar: "tree-sitter-scala/tree-sitter-scala.wasm",
  on: {
    package_clause(node, w) {
      w.facts.module = [w.facts.module, field(node, "name").text].filter(Boolean).join(".");
      w.visit(field(node, "body"));
    },
    import_declaration(node, w) {
      const path = node.childrenForFieldName("path").filter((n) => n.isNamed).map((n) => n.text).join(".");
      const selectors = childOf(node, "namespace_selectors");
      if (childOf(node, "namespace_wildcard")) return void w.import({ star: true, module: path }, node);
      if (!selectors) {
        const cut = path.lastIndexOf(".");
        return void w.import({ name: path.slice(cut + 1), module: path.slice(0, cut), member: path.slice(cut + 1) }, node);
      }
      for (const s of named(selectors)) {
        if (s.type === "namespace_wildcard") w.import({ star: true, module: path }, node);
        else if (s.type === "identifier") w.import({ name: s.text, module: path, member: s.text }, node);
        else w.import({ name: field(s, "alias")?.text, module: path, member: field(s, "name").text }, node);
      }
    },
    class_definition: declareType("class"),
    object_definition: declareType("class"),
    trait_definition: declareType("interface"),
    enum_definition: declareType("enum"),
    full_enum_case: declareType("class"),
    simple_enum_case(node, w) {
      w.def(node, "field", field(node, "name").text, { type: w.ownerDef()?.name });
    },
    function_definition: fn,
    function_declaration: fn,
    val_definition: value,
    var_definition: value,
    val_declaration: value,
    given_definition: value,
    enumerator(node, w) {
      const [target, over] = named(node);
      if (target?.type === "identifier" && over) w.local(target.text, /<-/.test(node.text) ? { each: w.expr(over) } : { value: w.expr(over) }, node);
      named(node).slice(1).forEach((n) => w.visit(n));
    },
    lambda_expression(node, w) {
      const list = field(node, "parameters");
      const names = !list ? [] : list.type === "identifier" ? [{ name: list.text }] : childrenOf(list, "binding", "identifier").map((b) => ({ name: field(b, "name")?.text ?? b.text, type: type(field(b, "type")) }));
      bindParams(names, node, w);
      const outer = w.over;
      w.over = null;
      named(node).filter((n) => n.id !== list?.id).forEach((n) => w.visit(n));
      w.over = outer;
    },
    case_clause(node, w) {
      const pattern = field(node, "pattern");
      if (pattern?.type === "typed_pattern") w.local(field(pattern, "pattern").text, { type: type(field(pattern, "type")) }, node);
      return false;
    },
    call_expression(node, w) {
      const callee = field(node, "function");
      const expr = w.expr(node);
      w.call(node, expr);
      if (callee.type === "field_expression") w.visit(field(callee, "value"));
      else if (callee.type !== "identifier") w.visit(callee);
      const outer = w.over;
      w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
      if (w.over && usesPlaceholder(field(node, "arguments"))) w.local("_", { each: w.over }, node);
      w.visit(field(node, "arguments"));
      w.over = outer;
    },
    // Scala calls methods without parentheses, so a chain may be a call too.
    field_expression(node, w) {
      const expr = w.expr(node);
      if (expr?.[0] === "dot") w.call(node, ["call", expr, [], {}, w.line(node)]);
      return useChain(node, w);
    },
    infix_expression(node, w) {
      const right = field(node, "right");
      w.call(node, w.expr(node));
      w.visit(field(node, "left"));
      const outer = w.over;
      w.over = w.expr(field(node, "left"));
      if (w.over && usesPlaceholder(right)) w.local("_", { each: w.over }, node);
      w.visit(right);
      w.over = outer;
    },
    instance_expression(node, w) {
      w.call(node, w.expr(node));
      w.children(node);
    },
    identifier: useChain,
    type_identifier: (node, w) => w.typeRef(type(node), node),
    annotation: (node, w) => w.visit(field(node, "arguments")),
  },
  exprs: {
    identifier: (n) => (n.text === "this" ? ["self"] : n.text === "super" ? ["super"] : id(n)),
    operator_identifier: id,
    wildcard: () => ["id", "_"],
    field_expression: (n, w) => ["dot", w.expr(field(n, "value")), field(n, "field").text],
    call_expression(n, w) {
      const given = field(n, "arguments");
      // `get("/orders") { … }` is given a block of code.
      const block = given?.type === "block" && (field(n, "function").type === "call_expression" || named(given).length > 1);
      return callExpr(n, w.expr(field(n, "function")), block ? [[spanOf(given)], {}] : args(given, w));
    },
    generic_function: (n, w) => w.expr(field(n, "function")),
    infix_expression: (n, w) => callExpr(n, ["dot", w.expr(field(n, "left")), field(n, "operator").text], [[w.expr(field(n, "right"))], {}]),
    instance_expression: (n, w) => newExpr(n, type(named(n)[0]), args(childOf(n, "arguments"), w)),
    parenthesized_expression: inside,
    string: (n) => ["str", n.text.replace(/^"+|"+$/g, "")],
    interpolated_string_expression: (n) => ["str", n.text.replace(/^\w+"+|"+$/g, "").replace(/\$(\{[^}]*\}|\w+)/g, "*")],
    block: (n, w) => w.expr(named(n).at(-1)) ?? spanOf(n),
    lambda_expression: (n) => spanOf(n),
    if_expression: (n, w) => w.expr(field(n, "consequence")),
  },
};
