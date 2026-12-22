import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, named, newExpr, spanOf, useChain } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];
const SIGNATURES = ["function_signature", "getter_signature", "setter_signature", "constructor_signature", "factory_constructor_signature", "constant_constructor_signature", "redirecting_factory_constructor_signature", "operator_signature"];

// Dart puts a type's name and arguments beside each other rather than in one node.
function typeIn(node) {
  const parts = named(node);
  const at = parts.findIndex((n) => n.type === "type_identifier");
  if (at < 0) return null;
  let name = parts[at].text;
  let next = at + 1;
  if (parts[next]?.type === "type_identifier") name += `.${parts[next++].text}`;
  const args = parts[next]?.type === "type_arguments" ? parts[next] : null;
  return args ? [name, ...typesIn(args)] : name;
}

function typesIn(node) {
  const found = [];
  const parts = named(node);
  parts.forEach((n, i) => {
    if (n.type === "type_identifier") found.push(parts[i + 1]?.type === "type_arguments" ? [n.text, ...typesIn(parts[i + 1])] : n.text);
  });
  return found;
}

const visibility = (name) => (name.startsWith("_") ? "private" : "public");
const text = (node) => node.text.replace(/^r?(['"]{3}|['"])|(['"]{3}|['"])$/g, "").replace(/\$(\{[^}]*\}|\w+)/g, "*");

const args = (node, w) =>
  argumentsOf(node ? childrenOf(node, "argument", "named_argument") : [], w, (n) => ({ name: n.type === "named_argument" ? childOf(n, "label")?.text.replace(/\s*:$/, "") : null, value: n }));

// `a.b(c).d` is a head followed by selectors, spread over the parent's children.
function chain(parts, node, w, from = null) {
  let expr = from;
  for (const part of parts) {
    if (part.type === "cascade_section") break;
    if (part.type === "selector" || part.type === "unconditional_assignable_selector" || part.type === "conditional_assignable_selector" || part.type === "cascade_selector" || part.type === "argument_part") {
      const inner = part.type === "selector" ? named(part)[0] : part;
      if (!inner) continue;
      if (inner.type === "argument_part") expr = callExpr(node, expr, args(childOf(inner, "arguments"), w));
      else if (/assignable_selector|cascade_selector/.test(inner.type)) {
        const name = childOf(inner, "identifier");
        expr = name ? ["dot", expr, name.text] : expr && ["item", expr];
      }
    } else expr = w.expr(part);
  }
  return expr;
}

const CHAIN = new Set(["identifier", "selector", "this", "super", "string_literal", "parenthesized_expression", "list_literal", "set_or_map_literal", "unconditional_assignable_selector", "const_object_expression", "new_expression", "assignable_expression"]);

const chainsIn = (node) => chainsOf(named(node));

function chainsOf(parts) {
  const groups = [];
  for (const part of parts) {
    if (part.type === "selector" && groups.at(-1)?.open) groups.at(-1).parts.push(part);
    else groups.push({ open: CHAIN.has(part.type), parts: [part] });
  }
  return groups;
}

function walkChain(parts, node, w, from) {
  const heads = [];
  let made = false;
  parts.forEach((part, i) => {
    heads.push(part);
    const inner = part.type === "selector" ? named(part)[0] : part;
    if (inner?.type !== "argument_part") return;
    made = true;
    const expr = chain(heads, part, w, from);
    w.call(part, expr);
    if (expr?.[1]?.[0] === "dot" && ["id", "self"].includes(expr[1][1]?.[0])) w.ref(expr[1][1], part);
    const outer = w.over;
    w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
    w.visit(inner);
    w.over = outer;
  });
  const whole = chain(parts, node, w, from);
  if (!made && whole && ["id", "dot"].includes(whole[0])) w.ref(whole, node);
  if (parts.length === 1 && !["identifier", "this", "super"].includes(parts[0].type)) w.visit(parts[0]);
  else if (made && whole?.[0] === "dot") w.ref(whole, node);
}

const walkAll = (node, w) => walkEach(named(node), w, node);

function walkEach(all, w, node) {
  for (const { open, parts } of chainsOf(all)) {
    if (open && (parts.length > 1 || ["identifier"].includes(parts[0].type))) walkChain(parts, node, w);
    else parts.forEach((p) => w.visit(p));
  }
}

const CASCADE_STEPS = new Set(["cascade_selector", "argument_part", "selector", "unconditional_assignable_selector", "conditional_assignable_selector"]);

// Each section of `Item()..pay()..total = 3` is said of what comes before the first one.
function cascade(node, w) {
  const siblings = named(node.parent);
  const before = siblings.slice(0, siblings.findIndex((n) => n.type === "cascade_section"));
  const parts = named(node);
  const end = parts.findIndex((n) => !CASCADE_STEPS.has(n.type));
  const steps = end < 0 ? parts : parts.slice(0, end);
  walkChain(steps, node, w, chain(chainsOf(before).at(-1).parts, node, w));
  walkEach(parts.slice(steps.length), w, node);
}

const valueOf = (node, w) => {
  const groups = chainsIn(node).filter((g) => !["label", "const_builtin", "cascade_section"].includes(g.parts[0].type));
  return groups.length ? chain(groups.at(-1).parts, node, w) : null;
};

function params(list) {
  if (!list) return [];
  return named(list).flatMap((p) => {
    if (p.type === "optional_formal_parameters") return params(p);
    if (p.type !== "formal_parameter") return [];
    const own = childOf(p, "constructor_param");
    if (own) return [{ name: named(own).at(-1).text, own: true }];
    return [{ name: field(p, "name")?.text ?? childOf(p, "identifier")?.text, type: typeIn(p) }];
  });
}

const annotations = (list, w) => list.map((a) => callExpr(a, ["id", field(a, "name").text], args(childOf(a, "arguments"), w)));

function signature(node) {
  if (SIGNATURES.includes(node.type)) return node;
  return named(node).map((n) => (SIGNATURES.includes(n.type) ? n : null)).find(Boolean);
}

function fn(node, body, marks, w) {
  const made = signature(node);
  if (!made) return;
  const names = made.childrenForFieldName("name").filter((n) => n.type === "identifier");
  const name = names.at(-1)?.text ?? childOf(made, "identifier")?.text;
  if (!name) return;
  const owner = w.ownerDef();
  const inType = TYPE_KINDS.includes(owner?.kind);
  const list = childOf(made, "formal_parameter_list") ?? field(made, "parameters");
  const declared = params(list);
  const isConstructor = /constructor/.test(made.type);
  const returned = isConstructor ? owner?.name : typeIn(made);
  const index = w.def(made, inType ? "method" : "function", name, {
    end: undefined,
    decorators: annotations(marks, w),
    override: marks.some((m) => field(m, "name").text === "override") || undefined,
    visibility: visibility(name),
    abstract: inType && !body && !isConstructor ? true : undefined,
    property: made.type === "getter_signature" || undefined,
    params: declared.map((p) => (p.own ? { name: p.name, type: p.type } : p)),
    type: returned,
  });
  if (body) w.facts.defs[index].end = body.endPosition.row + 1;
  w.within(index, () => {
    declared.forEach((p) => w.typeRef(p.type, made));
    w.typeRef(returned, made);
    if (body) w.visit(body);
  });
}

function variables(node, w, declare) {
  const declared = typeIn(node);
  w.typeRef(declared, node);
  const single = named(node).filter((n) => ["initialized_variable_definition", "initialized_identifier", "static_final_declaration"].includes(n.type));
  const lists = childrenOf(node, "initialized_identifier_list", "static_final_declaration_list", "identifier_list").flatMap(named);
  for (const v of [...single, ...lists]) {
    const name = field(v, "name") ?? childOf(v, "identifier") ?? (v.type === "identifier" ? v : null);
    if (!name) continue;
    const parts = named(v).filter((n) => n.startIndex > name.endIndex && !["type_identifier", "type_arguments"].includes(n.type));
    const kind = declared ?? typeIn(v);
    declare(name.text, { type: kind, value: parts.length ? chain(parts, v, w) : null }, v);
    if (parts.length) walkParts(parts, v, w);
  }
}

function walkParts(all, node, w) {
  const parts = all.filter((n) => n.type !== "cascade_section");
  all.filter((n) => n.type === "cascade_section").forEach((n) => w.visit(n));
  if (parts.length > 1 || parts[0].type === "identifier") walkChain(parts, node, w);
  else w.visit(parts[0]);
}

// Declarations and their bodies are siblings, so read a container's children in order.
function container(node, w) {
  let marks = [];
  const parts = named(node);
  parts.forEach((part, i) => {
    if (part.type === "annotation") return marks.push(part);
    const next = parts[i + 1];
    const body = next?.type === "function_body" ? next : null;
    if (part.type === "function_body") return;
    if (part.type === "method_signature" || SIGNATURES.includes(part.type)) fn(part, body, marks, w);
    else if (part.type === "declaration") {
      if (signature(part)) fn(part, body, marks, w);
      else variables(part, w, (name, props, at) => w.def(at, "field", name, { ...props, visibility: visibility(name), decorators: annotations(marks, w) }));
    } else if (["type_identifier", "type_arguments", "const_builtin", "final_builtin", "inferred_type", "nullable_type", "void_type"].includes(part.type)) return;
    else if (part.type === "static_final_declaration_list" || part.type === "initialized_identifier_list") {
      for (const v of named(part)) {
        const name = childOf(v, "identifier");
        const rest = named(v).slice(1);
        const before = named(node).slice(0, i).at(-1);
        w.def(v, "constant", name.text, { type: before?.type === "type_identifier" ? before.text : null, value: rest.length ? chain(rest, v, w) : null, visibility: visibility(name.text) });
        if (rest.length) walkParts(rest, v, w);
      }
    } else {
      w.marks = marks;
      w.visit(part);
      w.marks = [];
    }
    marks = [];
  });
}

const declareType = (kind) => (node, w) => {
  const name = field(node, "name") ?? childOf(node, "identifier");
  const supers = [field(node, "superclass"), field(node, "interfaces"), ...childrenOf(node, "superclass", "interfaces", "mixins")].filter(Boolean);
  const bases = [...new Map(supers.map((s) => [s.id, s])).values()].flatMap((s) => [...typesIn(s), ...childrenOf(s, "mixins").flatMap(typesIn)]);
  const isAbstract = /^\s*(abstract|sealed)\b/.test(node.text);
  const index = w.def(node, kind, name.text, { bases, decorators: annotations(w.marks ?? [], w), visibility: visibility(name.text), abstract: isAbstract || undefined });
  w.within(index, () => {
    bases.forEach((b) => w.typeRef(b, node));
    const body = field(node, "body") ?? childOf(node, "class_body", "enum_body", "extension_body");
    if (body) body.type === "enum_body" ? enumBody(body, w) : container(body, w);
  });
};

function enumBody(node, w) {
  for (const c of childrenOf(node, "enum_constant")) w.def(c, "field", (field(c, "name") ?? childOf(c, "identifier")).text, { type: w.ownerDef()?.name, static: true });
  container(node, w);
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-dart.wasm",
  on: {
    program: container,
    import_or_export(node, w) {
      const uri = node.text.match(/['"]([^'"]+)['"]/)?.[1];
      const alias = node.text.match(/\bas\s+(\w+)/)?.[1];
      w.import(alias ? { name: alias, module: uri } : { star: true, module: uri }, node);
    },
    part_directive: () => {},
    part_of_directive: () => {},
    class_definition: declareType("class"),
    mixin_declaration: declareType("class"),
    extension_type_declaration: declareType("class"),
    enum_declaration: declareType("enum"),
    enum_constant: () => {},
    extension_declaration(node, w) {
      const target = typeIn(node);
      const name = childOf(node, "identifier")?.text ?? `extension@${w.line(node)}`;
      const index = w.def(node, "class", name, { extends: target });
      w.within(index, () => container(childOf(node, "extension_body") ?? node, w));
    },
    local_variable_declaration: (node, w) => variables(node, w, (name, props, at) => w.local(name, props, at)),
    local_function_declaration: (node, w) => fn(childOf(node, "lambda_expression") ?? node, childOf(childOf(node, "lambda_expression") ?? node, "function_body"), [], w),
    for_loop_parts(node, w) {
      const name = field(node, "name");
      const over = named(node).filter((n) => name && n.startIndex > name.endIndex);
      const declared = typeIn(node);
      if (name && /\bin\b/.test(node.text)) w.local(name.text, declared ? { type: declared } : { each: chain(over, node, w) }, node);
      if (name && /\bin\b/.test(node.text)) return over.length ? walkParts(over, node, w) : undefined;
      walkAll(node, w);
    },
    pattern_variable_declaration: walkAll,
    function_expression(node, w) {
      const declared = params(childOf(node, "formal_parameter_list"));
      bindParams(declared.map(({ name, type }) => ({ name, type })), node, w);
      const outer = w.over;
      w.over = null;
      named(node).filter((n) => n.type !== "formal_parameter_list").forEach((n) => w.visit(n));
      w.over = outer;
    },
    function_expression_body: walkAll,
    argument: walkAll,
    named_argument: walkAll,
    new_expression: construct,
    const_object_expression: construct,
    type_identifier: (node, w) => w.typeRef(node.text, node),
    cascade_section: cascade,
    annotation: () => {},
    label: () => {},
    function_body: walkAll,
    expression_statement: walkAll,
    return_statement: (node, w) => {
      w.returns(valueOf(node, w));
      walkAll(node, w);
    },
    ...Object.fromEntries(
      ["block", "if_statement", "conditional_expression", "logical_and_expression", "logical_or_expression", "equality_expression", "relational_expression", "additive_expression", "multiplicative_expression", "if_null_expression", "unary_expression", "assignment_expression", "assignable_expression", "parenthesized_expression", "list_literal", "set_or_map_literal", "pair", "spread_element", "if_element", "for_element", "throw_expression", "await_expression", "type_cast_expression", "type_test_expression", "switch_statement", "switch_expression", "switch_statement_case", "switch_expression_case", "yield_statement", "template_substitution", "string_literal", "while_statement", "do_statement", "assert_statement", "postfix_expression", "throw_expression_without_cascade", "for_statement", "try_statement", "initializers", "field_initializer", "initializer_list_entry"].map((t) => [t, walkAll]),
    ),
  },
  exprs: {
    identifier: id,
    this: () => ["self"],
    super: () => ["super"],
    string_literal: (n) => ["str", text(n)],
    argument: (n, w) => valueOf(n, w),
    named_argument: (n, w) => valueOf(n, w),
    parenthesized_expression: (n, w) => valueOf(n, w),
    unary_expression: (n, w) => valueOf(n, w),
    await_expression: (n, w) => valueOf(n, w),
    if_null_expression: (n, w) => (chainsIn(n)[0] ? chain(chainsIn(n)[0].parts, n, w) : null),
    conditional_expression: (n, w) => (chainsIn(n)[1] ? chain(chainsIn(n)[1].parts, n, w) : null),
    type_cast_expression: (n) => ["type", typeIn(childOf(n, "type_cast") ?? n)],
    new_expression: (n, w) => newExpr(n, typeIn(n), args(childOf(n, "arguments"), w)),
    const_object_expression: (n, w) => newExpr(n, typeIn(n), args(childOf(n, "arguments"), w)),
    list_literal: (n, w) => ["list", chainsIn(n).filter((g) => g.parts[0].type !== "type_arguments").map((g) => chain(g.parts, n, w))],
    function_expression: (n) => spanOf(n),
  },
};

function construct(node, w) {
  w.call(node, w.expr(node));
  w.visit(childOf(node, "arguments"));
}
