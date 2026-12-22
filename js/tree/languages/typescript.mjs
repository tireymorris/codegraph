import { argumentsOf, bindParams, callExpr, childOf, childrenOf, field, id, inside, named, newExpr, spanOf, typeParameters, useChain, visitCall } from "../facts.mjs";

const TYPE_KINDS = ["class", "interface", "enum"];
const FUNCTIONS = ["arrow_function", "function_expression", "generator_function"];
const PRIMITIVES = new Set(["string", "number", "boolean", "null", "undefined", "void", "any", "unknown", "never", "object", "bigint", "symbol"]);

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type_annotation":
    case "readonly_type":
    case "parenthesized_type":
    case "optional_type":
    case "asserts":
      return type(named(node)[0]);
    case "type_identifier":
    case "nested_type_identifier":
    case "identifier":
    case "predefined_type":
      return node.text;
    case "member_expression":
      return node.text;
    case "generic_type":
      return [type(field(node, "name") ?? named(node)[0]), ...named(childOf(node, "type_arguments")).map((n) => type(n) ?? "unknown")];
    case "array_type":
      return ["[]", type(named(node)[0]) ?? "unknown"];
    case "tuple_type":
      return ["tuple", ...named(node).map((n) => type(n) ?? "unknown")];
    case "type_query":
      return ["typeof", named(node)[0].text];
    case "object_type":
      return ["{}", ...childrenOf(node, "property_signature").map((p) => [keyOf(field(p, "name")), annotated(p)])];
    case "union_type":
    case "intersection_type":
      return named(node).map(type).flatMap((t) => (t === null ? [] : [t])).find((t) => !PRIMITIVES.has(t)) ?? null;
    default:
      return null;
  }
}

const annotated = (node, name = "type") => type(field(node, name));
const text = (node) => named(node).map((n) => (n.type === "string_fragment" || n.type === "escape_sequence" ? n.text : n.type === "template_substitution" ? "*" : "")).join("");
const args = (node, w) => argumentsOf(node && node.type === "arguments" ? named(node) : [], w, (n) => ({ value: n }));
const keyOf = (node) => (node?.type === "string" ? text(node) : node?.type === "computed_property_name" ? null : node?.text);

const withTypes = (fn, node) => {
  const list = field(node, "type_arguments");
  return fn && list ? [...fn, named(list).map(type)] : fn;
};

const decoratorsOf = (node) => childrenOf(node, "decorator").map((d) => named(d)[0]);

function decorators(nodes, w) {
  nodes.forEach((n) => n.type === "call_expression" && w.visit(field(n, "arguments")));
  return nodes.map((n) => w.expr(n)).filter(Boolean);
}

function parameters(node, w) {
  if (!node) return [];
  if (node.type === "identifier") return [{ name: node.text }];
  return childrenOf(node, "required_parameter", "optional_parameter").map((p) => {
    const pattern = field(p, "pattern");
    return {
      name: pattern?.type === "identifier" ? pattern.text : `_${p.startIndex}`,
      type: annotated(p),
      value: w.expr(field(p, "value")),
      decorators: decoratorsOf(p).map((d) => w.expr(d)),
      pattern,
      member: Boolean(childOf(p, "accessibility_modifier")) || /^\s*(?:@\w+\([^)]*\)\s*)*readonly\b/.test(p.text),
      node: p,
    };
  });
}

// `const { store, ...rest } = props` names parts of a value.
function bind(pattern, value, w, node, declared = null) {
  if (!pattern) return;
  switch (pattern.type) {
    case "identifier":
      return w.local(pattern.text, { type: declared, value }, node);
    case "object_pattern":
      for (const part of named(pattern)) {
        if (part.type === "shorthand_property_identifier_pattern") bindPart(part.text, part.text, value, w, node, declared);
        else if (part.type === "object_assignment_pattern") bindPart(field(part, "left").text, field(part, "left").text, value, w, node, declared, w.expr(field(part, "right")));
        else if (part.type === "pair_pattern") {
          const key = keyOf(field(part, "key"));
          const target = field(part, "value");
          if (target.type === "identifier") bindPart(target.text, key, value, w, node, declared);
          else bind(target, key && (value || declared) ? ["dot", declared ? ["type", declared] : value, key] : null, w, node);
        }
      }
      return;
    case "array_pattern":
      named(pattern).forEach((part, i) => part.type === "identifier" && w.local(part.text, { value, part: i }, node));
      return;
    case "assignment_pattern":
      return bind(field(pattern, "left"), value, w, node, declared);
  }
}

function bindPart(name, key, value, w, node, declared, fallback) {
  const read = declared ? ["dot", ["type", declared], key] : value && ["dot", value, key];
  w.local(name, { value: read, fallback }, node);
  if (read) w.ref(read, node);
}

function body(node, declared, w) {
  declared.forEach((p) => {
    w.typeRef(p.type, p.node ?? node);
    if (p.pattern && p.pattern.type !== "identifier") bind(p.pattern, p.type ? null : ["id", p.name], w, p.node, p.type);
    if (p.node) w.visit(field(p.node, "value"));
  });
  w.typeRef(annotated(node, "return_type"), node);
  const code = field(node, "body");
  if (code && code.type !== "statement_block") w.returns(w.expr(code));
  w.visit(code);
}

const bare = (list) => list.map(({ name, type: kind, value, decorators: marks }) => ({ name, type: kind, value, decorators: marks?.length ? marks : undefined }));

function fn(node, w, kind, name, props = {}, at = node) {
  const declared = parameters(field(node, "parameters") ?? field(node, "parameter"), w);
  const index = w.def(at, kind, name, { params: bare(declared), type: annotated(node, "return_type"), generics: typeParameters(node), ...props });
  w.within(index, () => body(node, declared, w));
  return index;
}

const isExported = (node) => node.parent?.type === "export_statement" || undefined;
const isDefault = (node) => node.parent?.type === "export_statement" && childTokens(node.parent).includes("default");
const childTokens = (node) => {
  const words = [];
  for (let i = 0; i < node.childCount; i++) words.push(node.child(i).type);
  return words;
};

function passOn(name, expr, w) {
  if (expr) (w.facts.meta.exports ||= {})[name] = expr;
}

function declareClass(node, w, name = field(node, "name")?.text ?? "default") {
  const heritage = childOf(node, "class_heritage");
  const extended = heritage && childOf(heritage, "extends_clause");
  const wanted = heritage && childOf(heritage, "implements_clause");
  const base = extended && field(extended, "value");
  const baseArgs = extended && field(extended, "type_arguments");
  const baseName = base?.type === "call_expression" ? type(named(field(base, "arguments"))[0]) : type(base);
  const bases = [baseName && baseArgs ? [baseName, ...named(baseArgs).map(type)] : baseName, ...(wanted ? named(wanted).map(type) : [])].filter(Boolean);
  const marks = [...decoratorsOf(node), ...(node.parent?.type === "export_statement" ? decoratorsOf(node.parent) : [])];
  if (isDefault(node)) passOn("default", ["id", name], w);
  const index = w.def(node, "class", name, { bases, decorators: decorators(marks, w), exported: isExported(node), abstract: node.type.startsWith("abstract") || undefined });
  w.within(index, () => {
    bases.forEach((b) => w.typeRef(b, heritage));
    if (base?.type === "call_expression") w.visit(base);
    members(field(node, "body"), w);
  });
  return index;
}

function members(node, w) {
  let marks = [];
  for (const member of named(node)) {
    if (member.type === "decorator") {
      marks.push(named(member)[0]);
      continue;
    }
    const all = [...marks, ...decoratorsOf(member)];
    marks = [];
    const name = keyOf(field(member, "name"));
    const props = {
      visibility: name?.startsWith("#") ? "private" : (childOf(member, "accessibility_modifier")?.text ?? "public"),
      static: childTokens(member).includes("static") || undefined,
      override: childOf(member, "override_modifier") ? true : undefined,
      decorators: decorators(all, w),
    };
    if (member.type === "method_definition") {
      const index = fn(member, w, "method", name, { ...props, property: childTokens(member).includes("get") || undefined });
      if (name === "constructor") promote(member, w, w.facts.defs[index].parent);
    } else if (["method_signature", "abstract_method_signature"].includes(member.type)) fn(member, w, "method", name, { ...props, abstract: true });
    else if (member.type === "public_field_definition") {
      const value = field(member, "value");
      if (FUNCTIONS.includes(value?.type)) fn(value, w, "method", name, props, member);
      else {
        const index = w.def(member, "field", name, { ...props, type: annotated(member), value: w.expr(value) });
        w.typeRef(annotated(member), member);
        w.within(index, () => w.visit(value));
      }
    } else w.visit(member);
  }
}

// `constructor(private readonly orders: OrderService)` declares a field.
function promote(node, w, owner) {
  for (const p of parameters(field(node, "parameters"), w)) if (p.member) w.def(p.node, "field", p.name, { parent: owner, type: p.type, decorators: p.decorators, visibility: childOf(p.node, "accessibility_modifier")?.text ?? "public" });
}

function shape(node, w) {
  if (!node) return;
  for (const member of named(node)) {
    const name = keyOf(field(member, "name"));
    if (member.type === "method_signature") fn(member, w, "method", name, { abstract: true });
    else if (member.type === "property_signature") {
      w.def(member, "field", name, { type: annotated(member) });
      w.typeRef(annotated(member), member);
      w.visit(field(member, "type"));
    }
  }
}

const isRecord = (node) => node?.type === "object" && named(node).some((n) => n.type === "method_definition" || (n.type === "pair" && FUNCTIONS.includes(field(n, "value")?.type)));

// `export const orders = { find() {} }` works like a class with static methods.
function record(node, w, name, at, props) {
  const index = w.def(at, "class", name, { ...props, tag: "object" });
  w.within(index, () => {
    for (const part of named(node)) {
      if (part.type === "method_definition") fn(part, w, "method", keyOf(field(part, "name")), { static: true });
      else if (part.type === "pair") {
        const value = field(part, "value");
        const key = keyOf(field(part, "key"));
        if (FUNCTIONS.includes(value.type)) fn(value, w, "method", key, { static: true }, part);
        else {
          if (key) w.def(part, "field", key, { value: w.expr(value) });
          w.visit(value);
        }
      } else w.visit(part);
    }
  });
}

const unwrapped = (node) => (["as_expression", "satisfies_expression", "parenthesized_expression", "non_null_expression"].includes(node?.type) ? unwrapped(named(node)[0]) : node);

const required = (node) => {
  const call = unwrapped(node);
  const callee = call?.type === "call_expression" ? field(call, "function") : null;
  const path = callee?.text === "require" && named(field(call, "arguments"))[0];
  return path?.type === "string" ? text(path) : null;
};

function declare(node, w) {
  const outer = ["class", "function", "method"].includes(w.ownerDef()?.kind);
  for (const d of childrenOf(node, "variable_declarator")) {
    const name = field(d, "name");
    const value = field(d, "value");
    const declared = annotated(d);
    const plain = unwrapped(value);
    const path = required(value);
    w.typeRef(declared, d);
    if (path && name.type === "identifier") w.import({ name: name.text, module: path, whole: true }, d);
    else if (path) {
      for (const part of named(name)) if (part.type === "shorthand_property_identifier_pattern") w.import({ name: part.text, module: path, member: part.text }, d);
        else if (part.type === "pair_pattern") w.import({ name: field(part, "value").text, module: path, member: keyOf(field(part, "key")) }, d);
    } else if (name.type !== "identifier") {
      bind(name, w.expr(value), w, d, declared);
      w.visit(value);
    } else if (FUNCTIONS.includes(plain?.type)) fn(plain, w, "function", name.text, { exported: isExported(node) }, d);
    else if (plain?.type === "class") declareClass(plain, w, name.text);
    else if (!outer && isRecord(plain)) record(plain, w, name.text, d, { exported: isExported(node) });
    else if (outer) {
      w.local(name.text, { type: declared, value: w.expr(value) }, d);
      w.visit(value);
    } else {
      const index = w.def(d, "constant", name.text, { type: declared, value: w.expr(value), exported: isExported(node) });
      w.within(index, () => w.visit(value));
    }
  }
}

function invoke(node, w) {
  const fnNode = field(node, "function") ?? field(node, "constructor");
  const path = required(node);
  if (path) return w.import({ name: `require@${path}`, module: path, whole: true }, node);
  if (fnNode.type === "import") {
    const target = named(field(node, "arguments"))[0];
    if (target?.type === "string") w.import({ name: `import@${w.line(node)}`, module: text(target) }, node);
    return;
  }
  const generic = field(node, "type_arguments");
  if (generic) named(generic).forEach((n) => w.typeRef(type(n), node));
  visitCall(node, w, fnNode, [field(node, "arguments")]);
}

function inline(node, w) {
  const declared = parameters(field(node, "parameters") ?? field(node, "parameter"), w);
  bindParams(declared.filter((p) => p.pattern?.type === "identifier" || !p.pattern), node, w);
  declared.forEach((p) => p.pattern && p.pattern.type !== "identifier" && bind(p.pattern, w.over ? ["item", w.over] : null, w, node, p.type));
  declared.forEach((p) => w.typeRef(p.type, p.node ?? node));
  const outer = w.over;
  w.over = null;
  w.visit(field(node, "body"));
  w.over = outer;
}

function element(node, w) {
  const name = field(node, "name");
  if (name && /^[A-Z]|\./.test(name.text)) w.ref(name.type === "identifier" ? id(name) : w.expr(name), node);
  if (/Route$/.test(name?.text ?? "")) routeElement(node, w);
  named(node).filter((n) => n.id !== name?.id).forEach((n) => w.visit(n));
}

// `<Route path="/orders" element={<Orders />}>` as a call of "<Route>".
function routeElement(node, w) {
  w.inRoute = true;
  const given = childrenOf(node, "jsx_attribute").map((n) => [["str", named(n)[0].text], named(n)[1] ? w.expr(named(n)[1]) : ["bool", true]]);
  w.inRoute = false;
  const whole = node.type === "jsx_opening_element" ? node.parent : node;
  w.facts.calls.push({ owner: w.owner, expr: ["call", ["id", "<Route>"], [["map", given], ["fn", w.line(whole), whole.endPosition.row + 1]], {}, w.line(node)], line: w.line(node) });
}

const shown = (node, w) => {
  const name = field(node, "name");
  const held = w.inRoute && node.parent?.type === "jsx_element" ? named(node.parent).slice(1).filter((n) => /^jsx_(element|self_closing_element)$/.test(n.type)) : [];
  return name ? ["jsx", w.expr(name), held.map((n) => w.expr(n))] : null;
};

function arrow(n, w) {
  const code = field(n, "body");
  const span = spanOf(n, bare(parameters(field(n, "parameters") ?? field(n, "parameter"), w)).map(({ name, type: kind }) => ({ name, type: kind })));
  return code && (["identifier", "member_expression"].includes(code.type) || (code.type === "call_expression" && code.text.startsWith("import("))) ? [...span, w.expr(code)] : span;
}

// `module.exports = …`, `exports.find = …` and `Order.prototype.save = …`.
function assign(node, w) {
  const left = field(node, "left");
  const right = unwrapped(field(node, "right"));
  const target = left.text.match(/^(?:module\.)?exports(?:\.(\w+))?$/);
  if (target && w.ownerDef()?.kind !== "function") {
    const name = target[1];
    const path = required(right);
    if (path) return w.import({ name: name ?? "default", module: path, ...(name ? { whole: true } : { star: true }) }, node);
    if (FUNCTIONS.includes(right.type)) return void fn(right, w, "function", name ?? field(right, "name")?.text ?? "default", { exported: true }, node), !name && field(right, "name") && passOn("default", id(field(right, "name")), w);
    if (right.type === "class") return void declareClass(right, w, name ?? field(right, "name")?.text ?? "default"), !name && field(right, "name") && passOn("default", id(field(right, "name")), w);
    if (!name && right.type === "object") {
      for (const part of named(right)) {
        const key = part.type === "shorthand_property_identifier" ? part.text : keyOf(field(part, part.type === "method_definition" ? "name" : "key") ?? part);
        const value = part.type === "pair" ? field(part, "value") : null;
        if (part.type === "method_definition") fn(part, w, "function", key, { exported: true });
        else if (value && FUNCTIONS.includes(value.type)) fn(value, w, "function", key, { exported: true }, part);
        else if (value && required(value)) w.import({ name: key, module: required(value), whole: true }, part);
        else {
          if (value) passOn(key, w.expr(value), w);
          w.visit(value ?? (part.type === "spread_element" ? part : null));
          if (part.type === "shorthand_property_identifier") w.ref(id(part), part);
        }
      }
      return;
    }
    passOn(name ?? "default", w.expr(right), w);
    return void w.visit(right);
  }
  const proto = left.text.match(/^(\w+)(\.prototype)?\.(\w+)$/);
  if (proto && proto[1] !== "this" && FUNCTIONS.includes(right?.type) && w.owner === null) return void fn(right, w, "method", proto[3], { of: proto[1], static: proto[2] ? undefined : true }, node);
  const own = left.type === "member_expression" && field(left, "object").type === "this" && w.ownerDef()?.name === "constructor";
  if (own) {
    const owner = w.ownerDef().parent;
    const name = field(left, "property").text;
    if (owner !== null && !w.facts.defs.some((d) => d.parent === owner && d.name === name)) w.def(node, "field", name, { parent: owner, from: w.owner, value: w.expr(right) });
  }
  if (left.type === "identifier") w.local(left.text, { value: w.expr(right) }, node);
  else w.visit(left);
  w.visit(field(node, "right"));
}

function exported(node, w) {
  const source = field(node, "source");
  const clause = childOf(node, "export_clause");
  if (source) {
    const module = text(source);
    if (clause) for (const s of childrenOf(clause, "export_specifier")) w.import({ name: (field(s, "alias") ?? field(s, "name")).text, module, member: field(s, "name").text }, node);
    else if (childOf(node, "namespace_export")) w.import({ name: named(childOf(node, "namespace_export"))[0].text, module }, node);
    else w.import({ star: true, module }, node);
    return;
  }
  if (clause) {
    for (const s of childrenOf(clause, "export_specifier")) {
      if (field(s, "alias")) passOn(field(s, "alias").text, id(field(s, "name")), w);
      w.ref(id(field(s, "name")), s);
    }
    return;
  }
  const value = unwrapped(field(node, "value"));
  if (!value) return void w.visit(field(node, "declaration"));
  if (FUNCTIONS.includes(value.type)) return void fn(value, w, "function", "default", { exported: true }, node);
  if (isRecord(value)) return void record(value, w, "default", node, { exported: true });
  if (value.type === "class") return void declareClass(value, w);
  passOn("default", w.expr(value), w);
  w.visit(value);
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-typescript.wasm",
  on: {
    import_statement(node, w) {
      const module = text(field(node, "source") ?? childOf(node, "string") ?? node);
      const clause = childOf(node, "import_clause");
      if (!clause) return void w.import({ name: `import@${w.line(node)}`, module }, node);
      for (const part of named(clause)) {
        if (part.type === "identifier") w.import({ name: part.text, module, member: "default" }, node);
        else if (part.type === "namespace_import") w.import({ name: named(part)[0].text, module }, node);
        else if (part.type === "named_imports") for (const s of childrenOf(part, "import_specifier")) w.import({ name: (field(s, "alias") ?? field(s, "name")).text, module, member: field(s, "name").text }, node);
      }
    },
    export_statement: exported,
    class_declaration: (node, w) => void declareClass(node, w),
    abstract_class_declaration: (node, w) => void declareClass(node, w),
    class: (node, w) => void declareClass(node, w, field(node, "name")?.text ?? `anonymous@${w.line(node)}`),
    interface_declaration(node, w) {
      const extended = childOf(node, "extends_type_clause");
      const bases = extended ? named(extended).map(type).filter(Boolean) : [];
      const index = w.def(node, "interface", field(node, "name").text, { bases, exported: isExported(node) });
      w.within(index, () => {
        bases.forEach((b) => w.typeRef(b, node));
        shape(field(node, "body"), w);
      });
    },
    type_alias_declaration(node, w) {
      const value = field(node, "value");
      const parts = value.type === "intersection_type" ? named(value) : [value];
      const objects = parts.filter((p) => p.type === "object_type");
      const others = parts.filter((p) => p.type !== "object_type").map(type).filter(Boolean);
      const index = w.def(node, "interface", field(node, "name").text, objects.length ? { bases: others, exported: isExported(node) } : { alias: type(value), exported: isExported(node) });
      w.within(index, () => (objects.length ? (objects.forEach((o) => shape(o, w)), others.forEach((o) => w.typeRef(o, node))) : w.visit(value)));
    },
    enum_declaration(node, w) {
      const index = w.def(node, "enum", field(node, "name").text, { exported: isExported(node) });
      w.within(index, () => {
        for (const m of named(field(node, "body"))) {
          const name = m.type === "enum_assignment" ? field(m, "name") : m;
          w.def(m, "field", keyOf(name), { static: true, value: m.type === "enum_assignment" ? w.expr(field(m, "value")) : null });
        }
      });
    },
    internal_module(node, w) {
      const index = w.def(node, "class", field(node, "name").text, { tag: "object", exported: isExported(node) });
      w.within(index, () => w.visit(field(node, "body")));
    },
    function_declaration: declareFunction,
    generator_function_declaration: declareFunction,
    function_signature: declareFunction,
    lexical_declaration: declare,
    variable_declaration: declare,
    arrow_function: inline,
    function_expression: inline,
    generator_function: inline,
    call_expression: invoke,
    new_expression(node, w) {
      w.call(node, w.expr(node));
      const generic = field(node, "type_arguments");
      if (generic) named(generic).forEach((n) => w.typeRef(type(n), node));
      w.visit(field(node, "arguments"));
    },
    assignment_expression: assign,
    for_in_statement(node, w) {
      const left = field(node, "left");
      const over = w.expr(field(node, "right"));
      if (childTokens(node).includes("of")) bind(left, over && ["item", over], w, node);
      else if (left?.type === "identifier") w.local(left.text, {}, node);
      w.visit(field(node, "right"));
      w.visit(field(node, "body"));
    },
    catch_clause(node, w) {
      const name = field(node, "parameter");
      if (name?.type === "identifier") w.local(name.text, {}, node);
      w.visit(field(node, "body"));
    },
    return_statement(node, w) {
      w.returns(w.expr(named(node)[0]));
      return false;
    },
    object(node, w) {
      for (const part of named(node)) {
        if (part.type === "shorthand_property_identifier") w.ref(id(part), part);
        else if (part.type === "pair") w.visit(field(part, "value"));
        else if (part.type === "method_definition") inline(part, w);
        else w.visit(part);
      }
    },
    jsx_opening_element: element,
    jsx_self_closing_element: element,
    jsx_attribute: (node, w) => named(node).slice(1).forEach((n) => w.visit(n)),
    member_expression: useChain,
    identifier: useChain,
    generic_type: (node, w) => w.typeRef(type(node), node),
    type_identifier: (node, w) => w.typeRef(type(node), node),
    nested_type_identifier: (node, w) => w.typeRef(type(node), node),
    decorator: () => {},
  },
  exprs: {
    identifier: id,
    this: () => ["self"],
    super: () => ["super"],
    member_expression: (n, w) => ["dot", w.expr(field(n, "object")), field(n, "property").text],
    subscript_expression: (n, w) => ["item", w.expr(field(n, "object"))],
    call_expression: (n, w) => (field(n, "function").type === "import" ? callExpr(n, ["id", "import"], args(field(n, "arguments"), w)) : callExpr(n, withTypes(w.expr(field(n, "function")), n), args(field(n, "arguments"), w))),
    new_expression(n, w) {
      const list = field(n, "type_arguments");
      const made = type(field(n, "constructor"));
      return newExpr(n, made && list ? [made, ...named(list).map(type)] : made, args(field(n, "arguments"), w));
    },
    await_expression: (n, w) => ["try", w.expr(named(n)[0])],
    parenthesized_expression: inside,
    non_null_expression: inside,
    satisfies_expression: inside,
    as_expression(n, w) {
      const to = type(named(n)[1]);
      return to && to !== "const" && !PRIMITIVES.has(to) ? ["type", to] : w.expr(named(n)[0]);
    },
    string: (n) => ["str", text(n)],
    template_string: (n) => ["str", text(n)],
    array: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    object: (n, w) => ["map", named(n).flatMap((p) => (p.type === "pair" ? [[["str", keyOf(field(p, "key"))], w.expr(field(p, "value"))]] : p.type === "shorthand_property_identifier" ? [[["str", p.text], id(p)]] : p.type === "method_definition" ? [[["str", keyOf(field(p, "name"))], spanOf(p)]] : []))],
    binary_expression(n, w) {
      const operator = field(n, "operator")?.type;
      if (operator === "+") return ["join", [w.expr(field(n, "left")), w.expr(field(n, "right"))]];
      return ["??", "||"].includes(operator) ? w.expr(field(n, "left")) : operator === "&&" ? w.expr(field(n, "right")) : null;
    },
    ternary_expression: (n, w) => w.expr(field(n, "consequence")) ?? w.expr(field(n, "alternative")),
    assignment_expression: (n, w) => w.expr(field(n, "right")),
    arrow_function: arrow,
    jsx_expression: (n, w) => w.expr(named(n)[0]),
    jsx_element: (n, w) => w.expr(named(n)[0]),
    jsx_opening_element: shown,
    jsx_self_closing_element: shown,
    function_expression: (n, w) => spanOf(n, bare(parameters(field(n, "parameters"), w)).map(({ name, type: kind }) => ({ name, type: kind }))),
    true: () => ["bool", true],
    false: () => ["bool", false],
  },
};

function declareFunction(node, w) {
  const name = field(node, "name")?.text ?? "default";
  if (isDefault(node) && name !== "default") passOn("default", ["id", name], w);
  fn(node, w, "function", name, { exported: isExported(node) });
}
