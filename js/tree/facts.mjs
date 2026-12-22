// File-local facts in one shape for every language; lib/codegraph/source/program.rb documents how they are read.
// Expressions: ["id",name] ["self"] ["super"] ["dot",expr,name] ["call",fn,args,kwargs,line] ["new",type,args,kwargs,line]
//   ["str",text] ["list",exprs] ["map",[[key,value]]] ["fn",firstLine,lastLine,params] ["item",expr] ["type",type] or null.
// Types: "Name" or ["Name", ...typeArguments], and ["{}", [key, type], ...] for an object written out.
const MAX_DEPTH = 40;

export class Facts {
  constructor(file, lang) {
    this.file = file;
    this.lang = lang;
    this.module = null;
    this.imports = [];
    this.defs = [];
    this.calls = [];
    this.vars = [];
    this.refs = [];
    this.meta = {};
    this.errors = [];
  }
}

export class Walker {
  constructor(facts, adapter, source) {
    this.facts = facts;
    this.adapter = adapter;
    this.source = source;
    this.owner = null;
    this.seenRefs = new Set();
    this.depth = 0;
  }

  line(node) {
    return node.startPosition.row + 1;
  }

  def(node, kind, name, props = {}) {
    const index = this.facts.defs.length;
    const { parent = this.owner, ...rest } = { generics: typeParameters(node), ...props };
    const def = { kind, name, parent, line: this.line(node), end: node.endPosition.row + 1 };
    for (const [key, value] of Object.entries(rest)) if (value != null && !(Array.isArray(value) && !value.length)) def[key] = value;
    this.facts.defs.push(def);
    return index;
  }

  within(owner, body) {
    const outer = this.owner;
    this.owner = owner;
    body();
    this.owner = outer;
  }

  ownerDef() {
    return this.owner === null ? null : this.facts.defs[this.owner];
  }

  enclosing(...kinds) {
    for (let index = this.owner; index !== null && index !== undefined; index = this.facts.defs[index].parent)
      if (kinds.includes(this.facts.defs[index].kind)) return index;
    return null;
  }

  call(node, expr) {
    if (expr) this.facts.calls.push({ owner: this.owner, expr, line: this.line(calleeName(node)) });
  }

  local(name, props, node) {
    if (name) this.facts.vars.push({ owner: this.owner, name, line: this.line(node), ...props });
  }

  import(props, node) {
    this.facts.imports.push({ line: this.line(node), owner: this.owner, ...props });
  }

  ref(expr, node) {
    if (!expr) return;
    const key = `${this.owner}|${this.line(node)}|${JSON.stringify(expr)}`;
    if (this.seenRefs.has(key)) return;
    this.seenRefs.add(key);
    this.facts.refs.push({ owner: this.owner, expr, line: this.line(node) });
  }

  typeRef(type, node) {
    if (!type) return;
    if (type[0] === "{}") type.slice(1).forEach(([, part]) => this.typeRef(part, node));
    else if (Array.isArray(type)) type.forEach((part) => this.typeRef(part, node));
    else this.ref(["type", type], node);
  }

  returns(expr) {
    const owner = this.ownerDef();
    if (owner && expr) (owner.returns ||= []).push(expr);
  }

  visit(node) {
    if (!node) return;
    const handler = this.adapter.on[node.type];
    if (handler && handler(node, this) !== false) return;
    this.children(node);
  }

  children(node) {
    for (const child of node.namedChildren) if (child) this.visit(child);
  }

  expr(node) {
    if (!node || this.depth > (this.adapter.depth ?? MAX_DEPTH)) return null;
    this.depth++;
    const read = this.adapter.exprs[node.type];
    const result = read ? read(node, this) : null;
    this.depth--;
    return result ?? null;
  }
}

export const field = (node, name) => node.childForFieldName(name);
export const named = (node) => node.namedChildren.filter((child) => child && child.type !== "comment");
export const childOf = (node, ...types) => named(node).find((child) => types.includes(child.type)) ?? null;
export const childrenOf = (node, ...types) => named(node).filter((child) => types.includes(child.type));
export const last = (list) => list[list.length - 1];
export const inside = (n, w) => w.expr(named(n)[0]);
export const id = (n) => ["id", n.text];
export const spanOf = (node, params = []) => ["fn", node.startPosition.row + 1, node.endPosition.row + 1, params];

// `f(a, name=b)`: positional and named arguments, given how a language spells one argument.
export function argumentsOf(list, w, read) {
  const args = [];
  const kwargs = {};
  for (const node of list) {
    const { name, value } = read(node);
    if (name) kwargs[name] = w.expr(value);
    else args.push(w.expr(value));
  }
  return [args, kwargs];
}

export const callExpr = (node, fn, [args, kwargs] = [[], {}]) => (fn ? ["call", fn, args, kwargs, calleeName(node).startPosition.row + 1] : null);
export const newExpr = (node, type, [args, kwargs] = [[], {}]) => (type ? ["new", type, args, kwargs, node.startPosition.row + 1] : null);

// `<T extends Order>` as [["T", "Order"]].
export function typeParameters(node) {
  const list = field(node, "type_parameters") ?? childOf(node, "type_parameters", "type_parameter_list");
  if (!list) return null;
  return named(list).flatMap((n) => {
    const [, name, bound] = n.text.match(/^(?:(?:in|out|reified|const|type)\s+)*([A-Za-z_]\w*)(?:\s*(?:extends|<:|:)\s*([\w.]+))?/) ?? [];
    return name ? [bound ? [name, bound] : [name]] : [];
  });
}

// Chains such as a.b.c count as one use; anything else keeps walking.
export function isChain(expr) {
  while (expr && expr[0] === "dot") expr = expr[1];
  return expr && (expr[0] === "id" || expr[0] === "self");
}

export function useChain(node, w) {
  const expr = w.expr(node);
  if (!isChain(expr)) return false;
  w.ref(expr, node);
}

// A chain can span lines, so a call sits where the name before its arguments does.
function calleeName(node) {
  const callee = field(node, "name") ?? field(node, "function") ?? (/call/.test(node.type) ? named(node)[0] : null);
  if (!callee) return node;
  const name = field(callee, "name") ?? field(callee, "field") ?? field(callee, "attribute") ?? named(callee).at(-1) ?? callee;
  return { startPosition: name.endPosition, startIndex: name.endIndex };
}

// Records the call, then walks its function (unless it's a plain name) and arguments. A function passed to
// `orders.each` receives what `orders` holds, so `w.over` remembers the receiver while the arguments are walked.
export function visitCall(node, w, fnNode, rest) {
  const expr = w.expr(node);
  w.call(node, expr);
  const chain = fnNode ? w.expr(fnNode) : null;
  if (fnNode && !isChain(chain)) w.visit(fnNode);
  else if (chain?.[0] === "dot") w.ref(chain[1], fnNode);
  const outer = w.over;
  w.over = expr?.[1]?.[0] === "dot" ? expr[1][1] : null;
  for (const part of rest) if (part) w.visit(part);
  w.over = outer;
}

// Gives a lambda's parameters their declared type, or what the collection it was passed to holds.
export function bindParams(params, node, w) {
  params.forEach((param, i) => {
    if (param.type) w.local(param.name, { type: param.type }, node);
    else if (w.over && i === params.length - 1) w.local(param.name, { each: w.over }, node);
    else w.local(param.name, {}, node);
  });
}

export const modifiers = (node) => childrenOf(node, "modifiers").flatMap((m) => m.text.split(/\s+/));
export const visibilityIn = (words, fallback) => ["public", "private", "protected", "internal"].find((word) => words.includes(word)) ?? fallback;
