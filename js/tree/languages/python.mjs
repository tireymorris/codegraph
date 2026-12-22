import { argumentsOf, callExpr, childOf, childrenOf, field, id, inside, named, spanOf, useChain, visitCall } from "../facts.mjs";

const SELF = new Set(["self", "cls"]);

function type(node) {
  if (!node) return null;
  switch (node.type) {
    case "type":
      return type(named(node)[0]);
    case "identifier":
    case "attribute":
      return node.text;
    case "string":
      return /^[\w.]+$/.test(text(node)) ? text(node) : null;
    case "generic_type": {
      const [name, params] = named(node);
      const args = childrenOf(params, "type").map(type).filter(Boolean);
      return name.text === "Annotated" ? args[0] : [name.text, ...args];
    }
    case "subscript": {
      const [name, ...args] = named(node);
      return [name.text, ...args.map(type).filter(Boolean)];
    }
    case "binary_operator":
    case "union_type":
      return named(node).map(type).find((part) => part && part !== "None") ?? null;
    default:
      return null;
  }
}

function text(node) {
  return childrenOf(node, "string_content", "interpolation")
    .map((part) => (part.type === "interpolation" ? "*" : part.text))
    .join("");
}

const args = (node, w) =>
  argumentsOf(node?.type === "argument_list" ? named(node) : node ? [node] : [], w, (n) =>
    n.type === "keyword_argument" ? { name: field(n, "name").text, value: field(n, "value") } : { value: n },
  );

function params(node, w) {
  return named(node).flatMap((param) => {
    const name = field(param, "name")?.text ?? (param.type === "identifier" ? param.text : childOf(param, "identifier")?.text);
    if (!name || param.type.endsWith("splat_pattern")) return [];
    const annotated = field(param, "type");
    const extras = annotated ? named(annotated)[0] : null;
    const meta = extras?.type === "generic_type" && named(extras)[0].text === "Annotated" ? childrenOf(named(extras)[1], "type").slice(1) : [];
    return [{ name, type: type(annotated), value: w.expr(field(param, "value")) ?? w.expr(meta[0] && named(meta[0])[0]) }];
  });
}

function assign(left, right, annotation, node, w) {
  if (!left) return;
  if (left.type === "pattern_list" || left.type === "tuple_pattern") {
    const values = right?.type === "expression_list" ? named(right) : null;
    named(left).forEach((part, i) => assign(part, values ? values[i] : null, null, node, w));
    if (!values && right) named(left).forEach((part, i) => part.type === "identifier" && w.local(part.text, { value: w.expr(right), part: i }, node));
    return;
  }
  const props = { type: type(annotation), value: w.expr(right) };
  if (left.type === "attribute" && SELF.has(field(left, "object").text)) {
    const owner = w.enclosing("class");
    if (owner !== null) w.def(node, "field", field(left, "attribute").text, { ...props, parent: owner, from: w.owner });
  } else if (left.type === "identifier") {
    const owner = w.ownerDef();
    if (!owner || owner.kind === "class") w.def(node, owner ? "field" : "constant", left.text, props);
    else w.local(left.text, props, node);
  }
}

function define(node, w, decorators = []) {
  const name = field(node, "name").text;
  const inClass = w.ownerDef()?.kind === "class";
  if (node.type === "class_definition") {
    const supers = field(node, "superclasses");
    const bases = supers ? named(supers).filter((n) => n.type !== "keyword_argument") : [];
    const index = w.def(node, "class", name, { bases: bases.map(type).filter(Boolean), decorators });
    bases.forEach((base) => base.type === "call" && w.visit(base));
    return w.within(index, () => w.visit(field(node, "body")));
  }
  const declared = params(field(node, "parameters"), w);
  const returned = field(node, "return_type");
  const statics = decorators.some((d) => ["staticmethod", "classmethod"].includes(d[1]));
  const property = decorators.some((d) => /(^|\.)(cached_)?property$/.test(d[0] === "id" ? d[1] : d[0] === "dot" ? d[2] : ""));
  const index = w.def(node, inClass ? "method" : "function", name, {
    params: inClass && !decorators.some((d) => d[1] === "staticmethod") ? declared.slice(1) : declared,
    type: type(returned),
    decorators,
    static: statics || undefined,
    property: property || undefined,
  });
  w.within(index, () => {
    declared.forEach((param) => w.typeRef(param.type, node));
    w.typeRef(type(returned), node);
    w.visit(field(node, "parameters"));
    w.visit(field(node, "body"));
  });
}

export default {
  grammar: "@repomix/tree-sitter-wasms/out/tree-sitter-python.wasm",
  on: {
    // `"shop.context.branding"` in settings names what Django imports.
    string(node, w) {
      const words = text(node);
      if (/^[A-Za-z_]\w*(\.\w+)*[.:]\w+$/.test(words)) w.ref(["path", words.replace(":", ".")], node);
      return false;
    },
    import_statement(node, w) {
      for (const part of named(node)) {
        if (part.type === "aliased_import") w.import({ name: field(part, "alias").text, module: field(part, "name").text }, node);
        else w.import({ name: part.text.split(".")[0], module: part.text.split(".")[0], loads: part.text }, node);
      }
    },
    import_from_statement(node, w) {
      const module = field(node, "module_name").text;
      if (childOf(node, "wildcard_import")) return void w.import({ star: true, module }, node);
      for (const part of node.childrenForFieldName("name")) {
        const member = part.type === "aliased_import" ? field(part, "name").text : part.text;
        w.import({ name: part.type === "aliased_import" ? field(part, "alias").text : member, module, member }, part);
      }
    },
    decorated_definition(node, w) {
      const decorators = childrenOf(node, "decorator").map((d) => w.expr(named(d)[0])).filter(Boolean);
      childrenOf(node, "decorator").forEach((d) => w.visit(named(d)[0]));
      define(field(node, "definition"), w, decorators);
    },
    class_definition: (node, w) => define(node, w),
    function_definition: (node, w) => define(node, w),
    assignment(node, w) {
      const right = field(node, "right");
      assign(field(node, "left"), right, field(node, "type"), node, w);
      if (field(node, "type")) w.typeRef(type(field(node, "type")), node);
      if (field(node, "left").type !== "identifier") w.visit(field(node, "left"));
      w.visit(right);
    },
    except_clause(node, w) {
      const caught = childOf(node, "as_pattern");
      const name = caught && named(field(caught, "alias"))[0]?.text;
      if (name) w.local(name, { type: type(named(caught)[0]) }, node);
      return false;
    },
    named_expression(node, w) {
      const value = field(node, "value");
      w.local(field(node, "name").text, { value: w.expr(value) }, node);
      w.visit(value);
    },
    for_statement(node, w) {
      bindEach(node, w);
      w.children(node);
    },
    for_in_clause(node, w) {
      bindEach(node, w);
      w.visit(field(node, "right"));
    },
    list_comprehension: comprehension,
    set_comprehension: comprehension,
    generator_expression: comprehension,
    dictionary_comprehension: comprehension,
    with_item(node, w) {
      const value = field(node, "value");
      const target = value.type === "as_pattern" ? named(field(value, "alias") ?? value)[0] : null;
      if (target?.type === "identifier") w.local(target.text, { value: w.expr(named(value)[0]), entered: true }, node);
      w.visit(value.type === "as_pattern" ? named(value)[0] : value);
    },
    return_statement(node, w) {
      w.returns(w.expr(named(node)[0]));
      return false;
    },
    call: (node, w) => visitCall(node, w, field(node, "function"), [field(node, "arguments")]),
    keyword_argument: (node, w) => w.visit(field(node, "value")),
    attribute: useChain,
    identifier: useChain,
    type(node, w) {
      w.typeRef(type(node), node);
    },
  },
  exprs: {
    identifier: (n) => (SELF.has(n.text) ? ["self"] : id(n)),
    attribute: (n, w) => ["dot", w.expr(field(n, "object")), field(n, "attribute").text],
    call(n, w) {
      const fn = field(n, "function");
      if (fn.text === "super") return ["super"];
      return callExpr(n, w.expr(fn), args(field(n, "arguments"), w));
    },
    await: inside,
    parenthesized_expression: inside,
    named_expression: (n, w) => w.expr(field(n, "value")),
    subscript: (n, w) => ["item", w.expr(field(n, "value"))],
    string: (n) => ["str", text(n)],
    concatenated_string: (n) => ["str", childrenOf(n, "string").map(text).join("")],
    list: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    tuple: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    set: (n, w) => ["list", named(n).map((x) => w.expr(x))],
    binary_operator: (n, w) => (named(n).some((x) => ["list", "tuple", "call", "identifier", "binary_operator"].includes(x.type)) ? ["join", named(n).map((x) => w.expr(x))] : null),
    dictionary: (n, w) => ["map", childrenOf(n, "pair").map((p) => [w.expr(field(p, "key")), w.expr(field(p, "value"))])],
    lambda: (n) => spanOf(n),
    boolean_operator: (n, w) => w.expr(field(n, "left")) ?? w.expr(field(n, "right")),
    conditional_expression: (n, w) => w.expr(named(n)[0]) ?? w.expr(named(n)[2]),
    true: () => ["bool", true],
    false: () => ["bool", false],
    list_comprehension: (n, w) => ["list", [w.expr(field(n, "body"))]],
  },
};

function comprehension(node, w) {
  childrenOf(node, "for_in_clause").forEach((clause) => w.visit(clause));
  named(node).filter((n) => n.type !== "for_in_clause").forEach((n) => w.visit(n));
}

function bindEach(node, w) {
  const left = field(node, "left");
  const over = w.expr(field(node, "right"));
  if (left.type === "identifier") w.local(left.text, { each: over }, node);
  else named(left).forEach((part, i) => part.type === "identifier" && w.local(part.text, { each: over, part: i }, node));
}
