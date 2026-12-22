import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, spanOf, useChain, visibilityIn } from "../facts.mjs";

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "user_type": {
      const names = childrenOf(node, "identifier").map((n) => n.text).join(".");
      const args = childOf(node, "type_arguments");
      return args ? [names, ...childrenOf(args, "type_projection").map((p) => type(named(p).at(-1))).filter(Boolean)] : names;
    }
    case "nullable_type":
    case "parenthesized_type":
    case "non_nullable_type":
      return type(named(node)[0]);
    default:
      return null;
  }
}

const TYPES = ["user_type", "nullable_type", "parenthesized_type", "function_type"];
const text = (node) => named(node).map((n) => (n.type === "interpolation" ? "*" : n.text)).join("");
const typeIn = (node) => type(childOf(node, ...TYPES));

function args(node, w) {
  const list = childOf(node, "value_arguments");
  const lambda = childOf(node, "annotated_lambda");
  const [positional, named_] = argumentsOf(list ? childrenOf(list, "value_argument") : [], w, (n) => {
    const parts = named(n);
    return parts.length > 1 && parts[0].type === "identifier" && /^\s*\w+\s*=/.test(n.text) ? { name: parts[0].text, value: parts.at(-1) } : { value: parts.at(-1) };
  });
  if (lambda) positional.push(spanOf(lambda));
  return [positional, named_];
}

const withTypes = (expr, list) => (expr && list ? [...expr, childrenOf(list, "type_projection").map((p) => type(named(p).at(-1)))] : expr);

function annotation(node, w) {
  const made = childOf(node, "constructor_invocation");
  const name = type(childOf(made ?? node, "user_type"));
  return callExpr(node, ["id", Array.isArray(name) ? name[0] : name], made ? args(made, w) : undefined);
}

function mods(node, w) {
  const list = childOf(node, "modifiers");
  const words = (list?.text ?? "").replace(/@[\w.:]+(\([^)]*\))?/g, " ").split(/\s+/);
  return {
    decorators: list ? childrenOf(list, "annotation").map((a) => annotation(a, w)) : [],
    visibility: visibilityIn(words, "public"),
    abstract: words.includes("abstract") || undefined,
    override: words.includes("override") || undefined,
    words,
  };
}

const params = (node) => childrenOf(node, "parameter", "class_parameter").map((p) => ({ name: childOf(p, "identifier").text, type: typeIn(p) }));

function declareType(node, w) {
  const { words, ...info } = mods(node, w);
  const kind = /^(?:[^{(]*\s)?interface\b/.test(node.text.slice(childOf(node, "modifiers")?.text.length ?? 0)) ? "interface" : words.includes("enum") || childOf(node, "enum_class_body") ? "enum" : "class";
  const name = childOf(node, "identifier")?.text ?? "Companion";
  const supers = childOf(node, "delegation_specifiers");
  const bases = supers ? childrenOf(supers, "delegation_specifier").map((d) => type(childOf(childOf(d, "constructor_invocation", "explicit_delegation") ?? d, "user_type"))).filter(Boolean) : [];
  const index = w.def(node, kind, name, { ...info, bases });
  w.within(index, () => {
    const primary = childOf(node, "primary_constructor");
    const list = primary && (childOf(primary, "class_parameters") ?? primary);
    for (const p of list ? childrenOf(list, "class_parameter") : []) {
      const { words: marks, ...rest } = mods(p, w);
      w.def(p, "field", childOf(p, "identifier").text, { ...rest, type: typeIn(p) });
      w.typeRef(typeIn(p), p);
      const declared = childOf(p, ...TYPES);
      named(p).filter((n) => n.startIndex > declared.startIndex).forEach((n) => w.visit(n));
    }
    bases.forEach((b) => w.typeRef(b, node));
    if (supers) for (const d of childrenOf(supers, "delegation_specifier")) childrenOf(d, "constructor_invocation").forEach((c) => w.visit(childOf(c, "value_arguments")));
    named(node).filter((n) => ["class_body", "enum_class_body"].includes(n.type)).forEach((n) => w.visit(n));
  });
}

function companion(node, w) {
  const owner = w.owner;
  if (owner !== null && w.ownerDef().kind !== "function") return w.within(owner, () => childrenOf(node, "class_body").forEach((n) => w.children(n)));
  declareType(node, w);
}

// `by lazy { Item() }` holds what its lambda ends with.
function delegated(node, w) {
  const lambda = /^lazy\b/.test(node.text) && node.descendantsOfType("lambda_literal")[0];
  return lambda ? w.expr(named(lambda).at(-1)) : ["item", w.expr(node)];
}

// `order.let { it.pay() }` gives its lambda the order itself, not something the order holds.
function handsOverReceiver(lambda) {
  const callee = named(lambda.parent.parent)[0];
  return callee?.type === "navigation_expression" && ["let", "also"].includes(named(callee).at(-1).text);
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-kotlin.wasm",
  on: {
    package_header(node, w) {
      w.facts.module = named(node)[0]?.text;
    },
    import(node, w) {
      const path = childOf(node, "qualified_identifier").text;
      const alias = childOf(node, "identifier")?.text;
      const cut = path.lastIndexOf(".");
      if (/\.\*\s*$/.test(node.text)) return void w.import({ star: true, module: path }, node);
      w.import({ name: alias ?? path.slice(cut + 1), module: path.slice(0, cut), member: path.slice(cut + 1) }, node);
    },
    class_declaration: declareType,
    object_declaration: declareType,
    companion_object: companion,
    enum_entry(node, w) {
      w.def(node, "field", childOf(node, "identifier").text, { type: w.ownerDef()?.name, static: true });
      w.children(node);
    },
    function_declaration(node, w) {
      const { words, ...info } = mods(node, w);
      const inType = ["class", "interface", "enum"].includes(w.ownerDef()?.kind);
      const name = field(node, "name").text;
      const nameAt = field(node, "name").startIndex;
      const receiver = named(node).find((n) => TYPES.includes(n.type) && n.startIndex < nameAt);
      const list = childOf(node, "function_value_parameters");
      const declared = list ? params(list) : [];
      const returned = type(named(node).find((n) => TYPES.includes(n.type) && n.startIndex > nameAt));
      const body = childOf(node, "function_body");
      const single = body && named(body)[0]?.type !== "block" ? w.expr(named(body)[0]) : null;
      const index = w.def(node, inType ? "method" : "function", name, {
        ...info,
        ...(receiver ? { extends: type(receiver), receiver: true } : {}),
        abstract: info.abstract || (w.ownerDef()?.kind === "interface" && !body) || undefined,
        params: declared,
        type: returned,
        returns: single ? [single] : undefined,
      });
      w.within(index, () => {
        declared.forEach((p) => w.typeRef(p.type, node));
        w.typeRef(returned, node);
        if (list) w.children(list);
        w.visit(body);
      });
    },
    return_expression(node, w) {
      w.returns(w.expr(named(node)[0]));
      return false;
    },
    parameter: () => {},
    secondary_constructor(node, w) {
      const index = w.def(node, "method", "constructor", { params: params(childOf(node, "function_value_parameters")) });
      w.within(index, () => w.children(node));
    },
    property_declaration(node, w) {
      const { words, ...info } = mods(node, w);
      const variable = childOf(node, "variable_declaration");
      const values = named(node).filter((n) => !["modifiers", "variable_declaration", "multi_variable_declaration", "getter", "setter", "property_delegate", "type_parameters", ...TYPES].includes(n.type));
      const delegate = childOf(node, "property_delegate");
      const value = values.at(-1);
      if (variable) {
        const name = childOf(variable, "identifier").text;
        const props = { type: typeIn(variable), value: delegate ? delegated(named(delegate)[0], w) : w.expr(value) };
        const owner = w.ownerDef();
        if (!owner || ["class", "interface", "enum"].includes(owner.kind)) w.def(node, owner ? "field" : "constant", name, { ...info, ...props });
        else w.local(name, props, node);
        w.typeRef(props.type, node);
      } else {
        const several = childOf(node, "multi_variable_declaration");
        if (several) childrenOf(several, "variable_declaration").forEach((v, i) => w.local(childOf(v, "identifier").text, { type: typeIn(v), value: w.expr(value), part: i }, node));
      }
      [value, delegate, childOf(node, "getter"), childOf(node, "setter")].forEach((n) => n && w.visit(n));
    },
    for_statement(node, w) {
      const variable = childOf(node, "variable_declaration");
      const parts = named(node);
      const over = variable ? parts[parts.findIndex((n) => n.id === variable.id) + 1] : null;
      if (over) w.local(childOf(variable, "identifier").text, { type: typeIn(variable), each: typeIn(variable) ? undefined : w.expr(over) }, node);
      parts.filter((n) => n.id !== variable?.id).forEach((n) => w.visit(n));
    },
    call_expression(node, w) {
      const fn = named(node)[0];
      const expr = w.expr(node);
      w.call(node, expr);
      const chain = w.expr(fn);
      if (chain?.[0] === "dot") w.visit(named(fn)[0]);
      else if (fn.type !== "identifier") w.visit(fn);
      const outer = w.over;
      w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
      named(node).slice(1).forEach((n) => w.visit(n));
      w.over = outer;
    },
    value_argument: (node, w) => w.visit(named(node).at(-1)),
    lambda_literal(node, w) {
      const list = childOf(node, "lambda_parameters");
      const declared = list ? childrenOf(list, "variable_declaration").map((v) => ({ name: childOf(v, "identifier").text, type: typeIn(v) })) : [{ name: "it" }];
      if (handsOverReceiver(node) && declared.length === 1 && !declared[0].type) w.local(declared[0].name, { value: w.over }, node);
      else bindParams(declared, node, w);
      const outer = w.over;
      w.over = null;
      named(node).filter((n) => n.id !== list?.id).forEach((n) => w.visit(n));
      w.over = outer;
    },
    callable_reference(node, w) {
      const parts = named(node);
      w.ref(parts.length > 1 ? ["dot", w.expr(parts[0]) ?? ["type", type(parts[0])], parts.at(-1).text] : id(parts[0]), node);
    },
    navigation_expression: useChain,
    identifier: useChain,
    user_type: (node, w) => w.typeRef(type(node), node),
  },
  exprs: {
    identifier: id,
    this_expression: () => ["self"],
    super_expression: () => ["super"],
    navigation_expression(n, w) {
      const parts = named(n);
      return ["dot", w.expr(parts[0]), parts.at(-1).text];
    },
    call_expression: (n, w) => callExpr(n, withTypes(w.expr(named(n)[0]), childOf(n, "type_arguments")), args(n, w)),
    parenthesized_expression: inside,
    postfix_expression: inside,
    unary_expression: inside,
    index_expression: (n, w) => ["item", w.expr(named(n)[0])],
    as_expression: (n) => ["type", type(named(n).at(-1))],
    string_literal: (n) => ["str", text(n)],
    multiline_string_literal: (n) => ["str", text(n)],
    collection_literal: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    if_expression: (n, w) => w.expr(named(n)[1]),
    elvis_expression: (n, w) => w.expr(named(n)[0]),
    binary_expression: (n, w) => (/\?:/.test(n.text) ? w.expr(named(n)[0]) : null),
    lambda_literal: (n) => spanOf(n),
    annotated_lambda: (n) => spanOf(n),
    callable_reference: (n, w) => named(n).length === 1 || /::class$/.test(n.text) ? ["type", n.text.replace(/::class$/, "")] : ["ref", w.expr(named(n)[0]), named(n).at(-1).text],
  },
};
