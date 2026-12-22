#!/usr/bin/env node
// Emits one JSON line of file-local semantic facts per input file; cross-file linking happens in indexer.rb.
import { createRequire } from "node:module";
import { fileURLToPath } from "node:url";
import { readFileSync } from "node:fs";
import path from "node:path";

const root = path.resolve(process.argv[2] || process.cwd());
const requireFrom = createRequire(import.meta.url);
const babel = requireFrom("@babel/parser");
const traverse = requireFrom("@babel/traverse").default;
const { VISITOR_KEYS } = requireFrom("@babel/types");
const sfc = requireFrom("@vue/compiler-sfc");

const HTTP_METHODS = {
  get: "GET",
  post: "POST",
  put: "PUT",
  patch: "PATCH",
  delete: "DELETE",
  _delete: "DELETE",
};
const I18N_FUNCTIONS = new Set(["$t", "$tc", "t", "tc"]);
const VUEX_HELPERS = new Set(["mapState", "mapGetters", "mapActions", "mapMutations", "mapFields", "mapMultiRowFields"]);
const HELPER_KIND = {
  mapState: "state",
  mapGetters: "getter",
  mapActions: "action",
  mapMutations: "mutation",
  mapFields: "state",
  mapMultiRowFields: "state",
};
const LIFECYCLE_HOOKS = new Set([
  "beforeCreate",
  "created",
  "beforeMount",
  "mounted",
  "beforeUpdate",
  "updated",
  "activated",
  "deactivated",
  "beforeDestroy",
  "destroyed",
  "errorCaptured",
  "setup",
  "render",
  "serverPrefetch",
]);
const OPTION_SECTIONS = new Set([
  "methods",
  "computed",
  "watch",
  "props",
  "data",
  "components",
  "mixins",
  "emits",
  "inject",
  "provide",
  "extends",
  "name",
  "template",
]);
const VUEX_SECTIONS = ["state", "getters", "mutations", "actions"];
const SVG_TAGS = new Set([
  "clipPath",
  "linearGradient",
  "radialGradient",
  "foreignObject",
  "textPath",
  "feBlend",
  "feColorMatrix",
  "feComponentTransfer",
  "feComposite",
  "feConvolveMatrix",
  "feDiffuseLighting",
  "feDisplacementMap",
  "feFlood",
  "feGaussianBlur",
  "feImage",
  "feMerge",
  "feMergeNode",
  "feMorphology",
  "feOffset",
  "feSpecularLighting",
  "feTile",
  "feTurbulence",
  "feDropShadow",
  "animateMotion",
  "animateTransform",
]);
const NON_PROP_ATTRS = new Set(["class", "style", "key", "ref", "slot", "is", "slot-scope", "scope"]);
const TEMPLATE_GLOBALS = new Set([
  "Math",
  "Date",
  "JSON",
  "Number",
  "String",
  "Object",
  "Array",
  "Boolean",
  "parseInt",
  "parseFloat",
  "isNaN",
  "isFinite",
  "undefined",
  "NaN",
  "Infinity",
  "encodeURIComponent",
  "decodeURIComponent",
  "window",
  "console",
  "true",
  "false",
  "null",
  "this",
  "arguments",
  "Intl",
  "RegExp",
  "BigInt",
  "require",
]);
const BUILTIN_METHODS = new Set([
  "push",
  "pop",
  "shift",
  "unshift",
  "splice",
  "slice",
  "concat",
  "join",
  "map",
  "filter",
  "reduce",
  "forEach",
  "find",
  "findIndex",
  "findLast",
  "some",
  "every",
  "includes",
  "indexOf",
  "sort",
  "reverse",
  "flat",
  "flatMap",
  "keys",
  "values",
  "entries",
  "assign",
  "freeze",
  "then",
  "catch",
  "finally",
  "toString",
  "toFixed",
  "trim",
  "split",
  "replace",
  "replaceAll",
  "match",
  "test",
  "toLowerCase",
  "toUpperCase",
  "startsWith",
  "endsWith",
  "padStart",
  "padEnd",
  "substring",
  "substr",
  "charAt",
  "get",
  "set",
  "has",
  "add",
  "delete",
  "clear",
  "apply",
  "call",
  "bind",
  "log",
  "warn",
  "error",
  "info",
  "debug",
  "stringify",
  "parse",
  "preventDefault",
  "stopPropagation",
  "querySelector",
  "querySelectorAll",
  "addEventListener",
  "removeEventListener",
  "getElementById",
  "setAttribute",
  "getAttribute",
  "appendChild",
  "removeChild",
  "focus",
  "blur",
  "resolve",
  "reject",
  "all",
  "isArray",
  "from",
  "max",
  "min",
  "round",
  "floor",
  "ceil",
  "abs",
  "now",
  "format",
  "clone",
  "toISOString",
  "valueOf",
  "localeCompare",
  "trimStart",
  "trimEnd",
  "at",
  "fill",
  "isInteger",
  "contains",
  "closest",
  "remove",
  "matches",
  "append",
  "prepend",
  "setTimeout",
  "clearTimeout",
  "json",
  "text",
]);

function readFileList() {
  const fromArgs = process.argv.slice(3);
  if (fromArgs.length) return fromArgs;
  return readFileSync(0, "utf8")
    .split("\n")
    .map((l) => l.trim())
    .filter(Boolean);
}

function lineAt(text, offset) {
  let line = 1;
  for (let i = 0; i < offset && i < text.length; i++) if (text.charCodeAt(i) === 10) line++;
  return line;
}

function propName(node) {
  if (!node) return null;
  if (node.type === "Identifier") return node.name;
  if (node.type === "PrivateName") return node.id.name;
  if (node.type === "StringLiteral" || node.type === "NumericLiteral") return String(node.value);
  if (node.type === "TemplateLiteral" && node.expressions.length === 0) return node.quasis[0].value.cooked;
  return null;
}

function keyName(prop) {
  if (prop.computed && prop.key.type !== "StringLiteral" && prop.key.type !== "TemplateLiteral") return null;
  return propName(prop.key);
}

function literalString(node) {
  if (!node) return null;
  if (node.type === "StringLiteral") return node.value;
  if (node.type === "TemplateLiteral" && node.expressions.length === 0) return node.quasis[0].value.cooked;
  return null;
}

function stringPattern(node) {
  if (!node) return null;
  if (node.type === "StringLiteral") return node.value;
  if (node.type === "TemplateLiteral") {
    return node.quasis.map((q, i) => q.value.cooked + (i < node.expressions.length ? ":param" : "")).join("");
  }
  if (node.type === "BinaryExpression" && node.operator === "+") {
    const left = stringPattern(node.left) ?? ":param";
    const right = stringPattern(node.right) ?? ":param";
    return left + right;
  }
  return null;
}

function urlPattern(node) {
  const raw = stringPattern(node);
  if (!raw) return null;
  const pathOnly = raw.replace(/^https?:\/\/[^/]+/, "").split(/[?#]/)[0];
  if (!pathOnly.startsWith("/")) return null;
  return pathOnly.replace(/:param(:param)+/g, ":param");
}

function isThisAlias(path, node) {
  if (node.type !== "Identifier") return false;
  const binding = path.scope.getBinding(node.name);
  return binding?.path.node.type === "VariableDeclarator" && binding.path.node.init?.type === "ThisExpression";
}

function memberChain(node) {
  const parts = [];
  let current = node;
  while (current) {
    if (current.type === "MemberExpression" || current.type === "OptionalMemberExpression") {
      const name = current.computed ? literalString(current.property) : current.property.name ?? current.property.id?.name;
      parts.unshift(name ?? "[]");
      current = current.object;
    } else if (current.type === "ThisExpression") {
      parts.unshift("this");
      break;
    } else if (current.type === "Identifier") {
      parts.unshift(current.name);
      break;
    } else {
      parts.unshift("?");
      break;
    }
  }
  return parts;
}

function isCallee(parent, node) {
  return (
    (parent?.type === "CallExpression" || parent?.type === "OptionalCallExpression" || parent?.type === "NewExpression") &&
    parent.callee === node
  );
}

function functionValue(node) {
  if (!node) return null;
  if (["FunctionExpression", "ArrowFunctionExpression"].includes(node.type)) return node;
  return null;
}

// `debounce(async () => { … }, 500)`
function wrappedFunction(node) {
  return node?.type === "CallExpression" ? functionValue(node.arguments[0]) : null;
}

function returnedObject(fn) {
  if (!fn) return null;
  if (fn.type === "ArrowFunctionExpression" && fn.body.type === "ObjectExpression") return fn.body;
  if (fn.type === "ArrowFunctionExpression" && fn.body.type !== "BlockStatement") return null;
  const body = fn.body?.body || [];
  for (let i = body.length - 1; i >= 0; i--) {
    if (body[i].type === "ReturnStatement" && body[i].argument?.type === "ObjectExpression") return body[i].argument;
  }
  return null;
}

function walkNode(node, parent, visit, locals) {
  if (!node || typeof node.type !== "string") return;
  if (visit(node, parent, locals) === false) return;
  let scoped = locals;
  if (["ArrowFunctionExpression", "FunctionExpression"].includes(node.type)) {
    scoped = new Set(locals);
    node.params.forEach((p) => patternNames(p).forEach((n) => scoped.add(n)));
  }
  for (const key of VISITOR_KEYS[node.type] || []) {
    const child = node[key];
    if (Array.isArray(child)) child.forEach((c) => walkNode(c, node, visit, scoped));
    else walkNode(child, node, visit, scoped);
  }
}

function patternNames(node) {
  if (!node) return [];
  switch (node.type) {
    case "Identifier":
      return [node.name];
    case "ObjectPattern":
      return node.properties.flatMap((p) => patternNames(p.type === "RestElement" ? p.argument : p.value));
    case "ArrayPattern":
      return node.elements.flatMap((e) => patternNames(e));
    case "AssignmentPattern":
      return patternNames(node.left);
    case "RestElement":
      return patternNames(node.argument);
    default:
      return [];
  }
}

function isReferencePosition(node, parent) {
  if (!parent) return true;
  if ((parent.type === "MemberExpression" || parent.type === "OptionalMemberExpression") && parent.property === node)
    return parent.computed;
  if ((parent.type === "ObjectProperty" || parent.type === "ObjectMethod") && parent.key === node) return parent.computed;
  return true;
}

class FileFacts {
  constructor(file) {
    this.file = file;
    this.imports = [];
    this.exports = [];
    this.decls = [];
    this.refs = [];
    this.indexed = [];
    this.component = null;
    this.vuex = { modules: [], registrations: [], usages: [] };
    this.globals = [];
    this.fetches = [];
    this.ref_calls = [];
    this.i18n = [];
    this.i18n_wrappers = [];
    this.i18n_candidates = [];
    this.key_literals = [];
    this.routes = [];
    this.options = [];
    this.errors = [];
    this.refKeys = new Set();
  }

  addRef(from, target, kind, line) {
    const key = JSON.stringify([from, target, kind, line]);
    if (this.refKeys.has(key)) return;
    this.refKeys.add(key);
    this.refs.push({ from, target, kind, line });
  }

  toJSON() {
    const { refKeys, ...rest } = this;
    return rest;
  }
}

// `RULES[country]` can reach every entry; `RULES["US"]` names one.
const picksByKey = (parent, node) =>
  isMemberExpression(parent) && parent.object === node && parent.computed && literalString(parent.property) === null && parent.property.type !== "NumericLiteral";

class ScriptExtractor {
  constructor(facts, { source, startLine, ts, isVue, setup }) {
    this.facts = facts;
    this.source = source;
    this.startLine = startLine;
    this.ts = ts;
    this.tsx = facts.file.endsWith(".tsx");
    this.isVue = isVue;
    this.setup = setup;
    this.declOf = new Map();
    this.declKeys = new Set();
    this.vuexSections = [];
    this.emitVars = new Set();
    this.propsVar = null;
    this.propDecls = new Map();
    this.nsHelpers = new Map();
    this.handled = new WeakSet();
    this.httpLocals = new Map();
    this.vuexImports = new Map();
    this.optionNodes = new WeakSet();
    this.vuexModuleNodes = new WeakSet();
    this.routesLocals = new Set();
    this.httpNamespaces = new Map();
  }

  run() {
    const ast = babel.parse(this.source, {
      sourceType: "module",
      startLine: this.startLine,
      errorRecovery: true,
      allowReturnOutsideFunction: true,
      allowImportExportEverywhere: true,
      plugins: this.ts
        ? ["typescript", "decorators-legacy", ...(this.tsx ? ["jsx"] : [])]
        : ["jsx", "decorators-legacy", "classProperties"],
    });
    traverse(ast, {
      Program: (path) => {
        this.programScope = path.scope;
        path.node.body.forEach((stmt) => this.collectStatement(stmt));
      },
    });
    traverse(ast, this.visitors());
    if (this.passesAllProps)
      for (const prop of new Set(this.propDecls.values()))
        this.facts.addRef(this.passesAllProps.from, { decl: prop }, "ref", this.passesAllProps.line);
    return this;
  }

  addDecl(key, name, kind, node, parent = null, extra = {}) {
    if (this.declKeys.has(key)) {
      this.declOf.set(node, key);
      return key;
    }
    this.declKeys.add(key);
    this.declOf.set(node, key);
    this.facts.decls.push({
      key,
      name,
      kind,
      parent,
      line: node.loc?.start.line,
      end_line: node.loc?.end.line,
      ...extra,
    });
    return key;
  }

  bindingTarget(name, scope = this.programScope) {
    const binding = scope?.getBinding(name);
    if (!binding) return null;
    if (binding.kind === "module") return { import: name };
    const destructured = binding.path.isVariableDeclarator?.() && binding.path.node.id.type !== "Identifier";
    const key = destructured ? (this.declKeys.has(name) ? name : null) : this.declOf.get(binding.path.node);
    return key ? { decl: key } : null;
  }

  valueTarget(node) {
    if (!node) return null;
    if (node.type === "Identifier") return this.bindingTarget(node.name);
    if (node.type === "MemberExpression" && node.object.type === "Identifier" && !node.computed) {
      const base = this.bindingTarget(node.object.name);
      if (base?.import) return { import: base.import, member: node.property.name };
      if (base?.decl) return { decl: `${base.decl}.${node.property.name}` };
    }
    if (node.type === "ArrowFunctionExpression" && node.body.type === "CallExpression" && node.body.callee.type === "Import") {
      const spec = literalString(node.body.arguments[0]);
      return spec ? { dynamic_import: spec } : null;
    }
    if (node.type === "CallExpression" && node.callee.type === "Import") {
      const spec = literalString(node.arguments[0]);
      return spec ? { dynamic_import: spec } : null;
    }
    return null;
  }

  stringValue(node, scope = this.programScope) {
    const literal = literalString(node);
    if (literal !== null) return { value: literal };
    if (node?.type === "Identifier") {
      const binding = scope?.getBinding(node.name);
      if (!binding) return null;
      if (binding.kind === "module") return { ref: { import: node.name } };
      const init = binding.path.node.init;
      const value = binding.constantViolations.length === 0 ? literalString(init) : null;
      return value !== null ? { value } : null;
    }
    if (node?.type === "MemberExpression" && !node.computed) {
      const target = this.valueTarget(node);
      if (target?.decl) {
        const decl = this.facts.decls.find((d) => d.key === target.decl);
        return decl?.value !== undefined ? { value: decl.value } : null;
      }
      return target ? { ref: target } : null;
    }
    return null;
  }

  keyOf(prop) {
    const name = keyName(prop);
    if (name !== null) return { value: name };
    return prop.computed ? this.stringValue(prop.key) : null;
  }

  routeHelper(node) {
    if (node?.type !== "CallExpression") return null;
    const chain = memberChain(node.callee);
    if (chain[0] === "window") chain.shift();
    if (chain.length !== 2 || !/_(path|url)$/.test(chain[1])) return null;
    if (!this.routesLocals.has(chain[0]) && chain[0] !== "Routes") return null;
    return chain[1].replace(/_(path|url)$/, "");
  }

  urlInfo(node, scope, depth = 0) {
    if (!node || depth > 2) return null;
    const helper = this.routeHelper(node);
    if (helper) return { helper };
    const url = urlPattern(node);
    if (url) return { url };
    if (node.type === "Identifier" && scope) {
      const binding = scope.getBinding(node.name);
      const init = binding?.path.node.init;
      if (binding && binding.constantViolations.length === 0 && init) return this.urlInfo(init, binding.path.scope, depth + 1);
    }
    return null;
  }

  collectStatement(stmt) {
    switch (stmt.type) {
      case "ImportDeclaration":
        return this.collectImport(stmt);
      case "ExportNamedDeclaration":
        return this.collectExportNamed(stmt);
      case "ExportDefaultDeclaration":
        return this.collectExportDefault(stmt);
      case "ExportAllDeclaration":
        this.facts.exports.push({
          star: true,
          source: stmt.source.value,
          as: stmt.exported?.name,
          line: stmt.loc.start.line,
        });
        return;
      default:
        return this.collectDeclaration(stmt);
    }
  }

  collectImport(stmt) {
    const source = stmt.source.value;
    const specifiers = stmt.specifiers.map((s) => {
      if (s.type === "ImportDefaultSpecifier") return { imported: "default", local: s.local.name };
      if (s.type === "ImportNamespaceSpecifier") return { imported: "*", local: s.local.name };
      return { imported: propName(s.imported), local: s.local.name };
    });
    this.facts.imports.push({
      source,
      specifiers,
      line: stmt.loc.start.line,
      type_only: stmt.importKind === "type",
    });
    for (const s of specifiers) {
      if (HTTP_METHODS[s.imported]) this.httpLocals.set(s.local, { method: HTTP_METHODS[s.imported], client: source });
      if (s.imported === "*" || s.imported === "default") this.httpNamespaces.set(s.local, source);
      if (source === "vuex" || source === "vuex-map-fields") this.vuexImports.set(s.local, s.imported);
      if (/(^|\/)[\w-]*routes(\.js)?(\.erb)?$/.test(source)) this.routesLocals.add(s.local);
    }
  }

  collectExportNamed(stmt) {
    const line = stmt.loc.start.line;
    if (stmt.declaration) {
      const names = this.collectDeclaration(stmt.declaration);
      names.forEach((name) => this.facts.exports.push({ name, local: name, line }));
      return;
    }
    for (const spec of stmt.specifiers) {
      const exported = propName(spec.exported);
      if (stmt.source) {
        const imported = spec.type === "ExportNamespaceSpecifier" ? "*" : propName(spec.local);
        this.facts.exports.push({
          name: exported,
          source: stmt.source.value,
          imported,
          line,
        });
      } else {
        this.facts.exports.push({
          name: exported,
          local: spec.local.name,
          line,
        });
      }
    }
  }

  collectExportDefault(stmt) {
    const line = stmt.loc.start.line;
    const decl = stmt.declaration;
    if ((decl.type === "FunctionDeclaration" || decl.type === "ClassDeclaration") && decl.id) {
      this.collectDeclaration(decl);
      this.facts.exports.push({ name: "default", local: decl.id.name, line });
      return;
    }
    if (decl.type === "Identifier") {
      this.facts.exports.push({ name: "default", local: decl.name, line });
      return;
    }
    const optionsObject = this.unwrapComponentCall(decl);
    if (this.isVue && optionsObject) {
      this.addDecl("default", "default", "component", decl);
      this.collectOptions(optionsObject, null, true);
      this.facts.exports.push({ name: "default", component: true, line });
      return;
    }
    const kind =
      functionValue(decl) || decl.type === "FunctionDeclaration" ? "function" : decl.type.startsWith("Class") ? "class" : "variable";
    this.addDecl("default", "default", kind, decl);
    this.facts.exports.push({ name: "default", local: "default", line });
    this.collectValue(decl, "default", 0);
  }

  unwrapComponentCall(node) {
    if (node.type === "ObjectExpression") return node;
    if (node.type === "CallExpression" && node.arguments[0]?.type === "ObjectExpression") {
      const chain = memberChain(node.callee).join(".");
      if (["defineComponent", "Vue.extend", "Vue.component"].includes(chain)) return node.arguments[0];
    }
    return null;
  }

  collectDeclaration(stmt) {
    if (stmt.type === "FunctionDeclaration" && stmt.id) {
      this.addDecl(stmt.id.name, stmt.id.name, "function", stmt);
      return [stmt.id.name];
    }
    if (stmt.type === "ClassDeclaration" && stmt.id) {
      this.collectClass(stmt, stmt.id.name);
      return [stmt.id.name];
    }
    if (stmt.type === "TSEnumDeclaration" || stmt.type === "TSInterfaceDeclaration" || stmt.type === "TSTypeAliasDeclaration") {
      this.addDecl(stmt.id.name, stmt.id.name, "type", stmt);
      return [stmt.id.name];
    }
    if (stmt.type !== "VariableDeclaration") {
      if (stmt.type === "ExpressionStatement") this.collectTopLevelExpression(stmt.expression);
      return [];
    }
    const names = [];
    for (const declarator of stmt.declarations) {
      if (declarator.id.type === "Identifier") {
        const name = declarator.id.name;
        const init = declarator.init;
        const kind = functionValue(init) ? "function" : init?.type === "ClassExpression" ? "class" : "variable";
        const value = literalString(init);
        this.addDecl(name, name, kind, declarator, null, {
          ...(this.setup ? { section: "setup" } : {}),
          ...(value !== null ? { value } : {}),
        });
        this.collectSetupMacros(name, init);
        if (init?.type === "ClassExpression") this.collectClassBody(init, name);
        else this.collectValue(init, name, 0);
        names.push(name);
      } else {
        this.collectDestructuring(declarator, names);
      }
    }
    return names;
  }

  collectDestructuring(declarator, names) {
    const init = declarator.init;
    const helperNs =
      init?.type === "CallExpression" && memberChain(init.callee).at(-1) === "createNamespacedHelpers"
        ? this.stringValue(init.arguments[0])
        : null;
    const helperNamespace = helperNs ? helperNs.value ?? "" : null;
    for (const prop of declarator.id.type === "ObjectPattern" ? declarator.id.properties : []) {
      if (prop.type !== "ObjectProperty" || prop.value.type !== "Identifier") continue;
      const local = prop.value.name;
      this.addDecl(local, local, "variable", prop, null, this.setup ? { section: "setup" } : {});
      if (helperNamespace !== null && VUEX_HELPERS.has(keyName(prop)))
        this.nsHelpers.set(local, {
          helper: keyName(prop),
          namespace: helperNamespace || null,
          namespace_ref: helperNs.ref,
        });
      names.push(local);
    }
    for (const name of patternNames(declarator.id)) {
      if (!this.declKeys.has(name)) {
        this.addDecl(name, name, "variable", declarator, null, this.setup ? { section: "setup" } : {});
        names.push(name);
      }
    }
  }

  collectSetupMacros(name, init) {
    if (!init || init.type !== "CallExpression") return;
    const callee = memberChain(init.callee).join(".");
    if (callee === "defineEmits") this.emitVars.add(name);
    if (["defineProps", "withDefaults"].includes(callee)) this.propsVar = name;
  }

  collectTopLevelExpression(expr) {
    if (expr.type === "CallExpression") {
      const callee = memberChain(expr.callee).join(".");
      if (callee === "Vue.component") {
        const tag = literalString(expr.arguments[0]);
        const target = this.valueTarget(expr.arguments[1]);
        if (tag && target) this.facts.globals.push({ tag, target, line: expr.loc.start.line });
      }
    }
  }

  collectClass(node, name) {
    this.addDecl(name, name, "class", node);
    this.collectClassBody(node, name);
  }

  collectClassBody(node, name) {
    for (const member of node.body.body) {
      const memberName = member.key && keyName(member);
      if (!memberName) continue;
      if (member.type === "ClassMethod" || member.type === "ClassPrivateMethod") {
        this.addDecl(`${name}.${memberName}`, memberName, "method", member, name, member.static ? { static: true } : {});
      } else if (member.type === "ClassProperty" && functionValue(member.value)) {
        this.addDecl(`${name}.${memberName}`, memberName, "method", member, name);
        this.declOf.set(member.value, `${name}.${memberName}`);
      }
    }
  }

  collectValue(node, key, depth) {
    if (!node || depth > 4) return;
    if (node.type === "CallExpression" && ["defineComponent", "Vue.extend"].includes(memberChain(node.callee).join("."))) {
      node = node.arguments[0];
    }
    const maker = ["NewExpression", "CallExpression"].includes(node?.type) ? memberChain(node.callee).join(".") : null;
    const fromVuex = maker === "createStore" && this.facts.imports.some((imp) => imp.source === "vuex");
    if (fromVuex || ["Vuex.Store", "Vuex.createStore"].includes(maker)) node = node.arguments[0];
    if (node?.type !== "ObjectExpression") return;
    const isOptions = !this.looksLikeVuexModule(node) && this.looksLikeOptions(node);
    if (isOptions) this.collectOptions(node, key, false);
    else if (this.looksLikeVuexModule(node)) this.collectVuexModule(node, key);
    for (const prop of node.properties) {
      if (prop.type === "SpreadElement") continue;
      const name = keyName(prop);
      if (!name) continue;
      const childKey = `${key}.${name}`;
      if (prop.type === "ObjectMethod" || functionValue(prop.value)) {
        this.addDecl(childKey, name, "function", prop, key);
        if (prop.value) this.declOf.set(prop.value, childKey);
      } else if (prop.value?.type === "ObjectExpression") {
        const keys = prop.value.properties.map((p) => p.key && keyName(p));
        const extra = keys.includes("handler")
          ? {
              action_object: true,
              root: prop.value.properties.some((p) => keyName(p) === "root" && p.value?.value === true) || undefined,
            }
          : {};
        this.addDecl(childKey, name, "variable", prop, key, extra);
        if (!isOptions || !["computed", "methods", "watch"].includes(name)) this.collectValue(prop.value, childKey, depth + 1);
      } else if (/^[A-Z][A-Z0-9_]*$/.test(name) && literalString(prop.value) !== null) {
        this.addDecl(childKey, name, "variable", prop, key, {
          value: literalString(prop.value),
        });
      }
    }
  }

  looksLikeVuexModule(node) {
    const keys = node.properties.map((p) => p.key && keyName(p)).filter(Boolean);
    const sections = keys.filter((k) => VUEX_SECTIONS.includes(k));
    return keys.includes("namespaced") || sections.length >= 2 || (sections.length === 1 && keys.includes("modules"));
  }

  looksLikeOptions(node) {
    const keys = node.properties.map((p) => p.key && keyName(p)).filter(Boolean);
    return (
      keys.some((k) => ["methods", "computed", "watch", "mixins", "data"].includes(k)) ||
      (keys.includes("props") && keys.some((k) => LIFECYCLE_HOOKS.has(k)))
    );
  }

  collectVuexModule(node, key) {
    this.vuexModuleNodes.add(node);
    const mod = {
      key,
      line: node.loc.start.line,
      namespaced: false,
      state: [],
      getters: [],
      mutations: [],
      actions: [],
      modules: [],
      section_refs: [],
    };
    for (const prop of node.properties) {
      const name = prop.key && keyName(prop);
      if (name === "namespaced") mod.namespaced = prop.value?.value === true;
      if (VUEX_SECTIONS.includes(name)) {
        const value = prop.type === "ObjectMethod" ? prop : prop.value;
        const obj = this.objectFromValue(value);
        const sectionKey = this.sectionKey(value, `${key}.${name}`);
        if (name !== "state") this.vuexSections.push({ key: sectionKey, module: key });
        if (!obj) {
          const target = value && this.valueTarget(value);
          if (target) mod.section_refs.push({ section: name, target });
        }
        for (const entry of obj?.properties || []) {
          if (entry.type === "SpreadElement") {
            const target = this.valueTarget(entry.argument);
            if (target) mod.section_refs.push({ section: name, target });
            continue;
          }
          const entryName = entry.key && keyName(entry);
          if (!entryName) continue;
          const entryKey = `${sectionKey}.${entryName}`;
          const objectAction = name === "actions" && entry.value?.type === "ObjectExpression" ? entry.value : null;
          const handler = objectAction?.properties.find((p) => keyName(p) === "handler");
          const root = objectAction?.properties.some((p) => keyName(p) === "root" && p.value?.value === true);
          mod[name].push({
            name: entryName,
            line: entry.loc.start.line,
            decl: entryKey,
            ...(root ? { root: true } : {}),
          });
          if (handler) {
            this.addDecl(entryKey, entryName, "function", handler, sectionKey, { section: "vuex_actions" });
            if (handler.value) this.declOf.set(handler.value, entryKey);
          } else if (name !== "state" && (entry.type === "ObjectMethod" || functionValue(entry.value) || wrappedFunction(entry.value))) {
            this.addDecl(entryKey, entryName, "function", entry, sectionKey, { section: `vuex_${name}` });
            if (entry.value) this.declOf.set(entry.value, entryKey);
          }
        }
      }
      if (name === "modules" && prop.value?.type === "ObjectExpression") {
        for (const entry of prop.value.properties) {
          const entryKey = entry.key && this.keyOf(entry);
          if (!entryKey) continue;
          const naming = entryKey.ref ? { name_ref: entryKey.ref } : { name: entryKey.value };
          if (entry.value?.type === "ObjectExpression") {
            const childKey = `${key}.modules.${entryKey.value ?? `L${entry.loc.start.line}`}`;
            this.collectValue(entry.value, childKey, 1);
            mod.modules.push({
              ...naming,
              target: { decl: childKey },
              line: entry.loc.start.line,
            });
          } else {
            const target = this.valueTarget(entry.value);
            if (target)
              mod.modules.push({
                ...naming,
                target,
                line: entry.loc.start.line,
              });
          }
        }
      }
    }
    this.facts.vuex.modules.push(mod);
  }

  // `const actions = { … }; export default { actions }` already defines each action under the constant.
  sectionKey(value, fallback) {
    const init = value?.type === "Identifier" ? this.programScope.getBinding(value.name)?.path.node.init : null;
    return init?.type === "ObjectExpression" ? value.name : fallback;
  }

  objectFromValue(value, depth = 0) {
    if (!value || depth > 3) return null;
    if (value.type === "ObjectExpression") return value;
    if (value.type === "ObjectMethod" || functionValue(value)) {
      const body = value.body;
      if (body?.type !== "BlockStatement") return this.objectFromValue(body, depth + 1);
      return returnedObject(value);
    }
    if (value.type === "Identifier") {
      const init = this.programScope.getBinding(value.name)?.path.node;
      if (init?.type === "VariableDeclarator") return this.objectFromValue(init.init, depth + 1);
      if (init?.type === "FunctionDeclaration") return returnedObject(init);
      return null;
    }
    if (value.type === "CallExpression") {
      const fromArgs = value.arguments.map((a) => this.objectFromValue(a, depth + 1)).find(Boolean);
      return fromArgs || (value.callee.type === "Identifier" ? this.objectFromValue(value.callee, depth + 1) : null);
    }
    return null;
  }

  resolveLocalObject(node) {
    if (node?.type !== "Identifier") return null;
    const binding = this.programScope.getBinding(node.name);
    const init = binding?.path.node.init;
    return init?.type === "ObjectExpression" ? init : null;
  }

  collectOptions(node, key, isComponent) {
    const prefix = isComponent ? "" : `${key}.`;
    this.optionNodes.add(node);
    const options = {
      key: key ?? "default",
      component: isComponent,
      members: {},
      mixins: [],
      components: [],
      props: [],
      emits: [],
      name: null,
      extends: null,
    };
    const member = (name, kind, prop, section, extra = {}) => {
      const memberKey = `${prefix}${name}`;
      this.addDecl(memberKey, name, kind, prop, isComponent ? null : key, {
        section,
        ...extra,
      });
      if (prop.value) this.declOf.set(prop.value, memberKey);
      options.members[name] = memberKey;
      return memberKey;
    };
    for (const prop of node.properties) {
      if (prop.type === "SpreadElement") continue;
      const section = keyName(prop);
      const value = prop.value;
      if (section === "name") options.name = literalString(value);
      else if (section === "props")
        this.collectPropsOption(value, (name, n) => {
          options.props.push({ name, line: n.loc.start.line });
          const key = member(name, "variable", n, "props");
          options.members[toCamel(name)] ??= key;
        });
      else if (section === "emits") this.stringsOrKeys(value).forEach(([name, n]) => options.emits.push({ name, line: n.loc.start.line }));
      else if (section === "data") {
        const obj = value?.type === "ObjectExpression" ? value : returnedObject(prop.type === "ObjectMethod" ? prop : functionValue(value));
        if (prop.type === "ObjectMethod")
          this.addDecl(`${prefix}data`, "data", "function", prop, isComponent ? null : key, { section: "hook" });
        for (const entry of obj?.properties || []) {
          const name = entry.key && keyName(entry);
          if (name) member(name, "variable", entry, "data");
        }
      } else if (section === "computed" || section === "methods") {
        for (const entry of value?.type === "ObjectExpression" ? value.properties : []) {
          if (entry.type === "SpreadElement") {
            this.collectMappedHelpers(entry.argument, (name, n, vuex) => member(name, "mapped", n, section, { vuex }));
            continue;
          }
          const name = keyName(entry);
          if (name) member(name, section === "methods" ? "function" : "computed", entry, section);
        }
      } else if (section === "watch") {
        for (const entry of value?.type === "ObjectExpression" ? value.properties : []) {
          const name = keyName(entry);
          if (!name) continue;
          const watchKey = `${prefix}watch:${name}`;
          this.addDecl(watchKey, name, "function", entry, isComponent ? null : key, { section: "watch" });
          if (entry.value) this.declOf.set(entry.value, watchKey);
          this.facts.addRef(watchKey, { this_member: name.split(".")[0], options: options.key }, "ref", entry.loc.start.line);
          const handler =
            literalString(entry.value) ?? literalString(entry.value?.properties?.find((p) => keyName(p) === "handler")?.value);
          if (handler) this.facts.addRef(watchKey, { this_member: handler, options: options.key }, "call", entry.loc.start.line);
        }
      } else if (section === "components") {
        for (const entry of value?.type === "ObjectExpression" ? value.properties : []) {
          const tag = entry.type === "ObjectProperty" ? keyName(entry) : null;
          const target = tag && this.valueTarget(entry.value);
          if (target)
            options.components.push({
              tag,
              target,
              line: entry.loc.start.line,
            });
        }
      } else if (section === "mixins") {
        for (const el of value?.type === "ArrayExpression" ? value.elements : []) {
          const target = this.valueTarget(el);
          if (target) options.mixins.push(target);
        }
      } else if (section === "extends") options.extends = this.valueTarget(value);
      else if (section && LIFECYCLE_HOOKS.has(section)) {
        const hookKey = member(section, "function", prop, "hook");
        if (section === "setup") this.collectSetupReturn(prop.type === "ObjectMethod" ? prop : functionValue(value), hookKey, member);
      } else if (section && !OPTION_SECTIONS.has(section) && (prop.type === "ObjectMethod" || functionValue(value))) {
        member(section, "function", prop, "option");
      }
    }
    this.facts.options.push(options);
    if (isComponent) this.componentOptions = options;
  }

  collectSetupReturn(fn, hookKey, member) {
    if (!fn) return;
    const ctx = fn.params[1];
    if (ctx?.type === "ObjectPattern") {
      ctx.properties.forEach((p) => p.key && keyName(p) === "emit" && p.value?.type === "Identifier" && this.emitVars.add(p.value.name));
    }
    const obj = returnedObject(fn);
    for (const entry of obj?.properties || []) {
      const name = entry.key && keyName(entry);
      if (name) member(name, "variable", entry, "setup");
    }
  }

  collectPropsOption(value, add) {
    this.stringsOrKeys(value).forEach(([name, node]) => add(name, node));
  }

  stringsOrKeys(value) {
    if (value?.type === "ArrayExpression") return value.elements.map((e) => [literalString(e), e]).filter(([n]) => n);
    if (value?.type === "ObjectExpression") return value.properties.map((p) => [p.key && keyName(p), p]).filter(([n]) => n);
    return [];
  }

  collectMappedHelpers(call, addMember) {
    if (call?.type !== "CallExpression") return;
    const helper = this.helperFor(call.callee);
    if (!helper) return;
    this.handled.add(call);
    for (const usage of this.mappedEntries(call, helper)) {
      this.facts.vuex.usages.push({ ...usage, from: null });
      if (addMember && usage.alias)
        addMember(usage.alias, usage.node, {
          kind: usage.kind,
          key: usage.key,
          namespace: usage.namespace,
          namespace_ref: usage.namespace_ref,
          path: usage.path,
        });
      delete usage.node;
    }
  }

  helperFor(callee) {
    if (callee.type !== "Identifier") return null;
    if (this.nsHelpers.has(callee.name)) return this.nsHelpers.get(callee.name);
    const imported = this.vuexImports.get(callee.name);
    if (VUEX_HELPERS.has(imported)) return { helper: imported, namespace: null };
    return null;
  }

  mappedEntries(call, helper) {
    let args = call.arguments;
    let namespace = helper.namespace;
    let namespaceRef = helper.namespace_ref || null;
    if (args.length > 1) {
      const ns = this.stringValue(args[0]);
      namespace = ns?.value ?? namespace;
      namespaceRef = ns?.ref ?? namespaceRef;
      args = args.slice(1);
    }
    const kind = HELPER_KIND[helper.helper];
    const map = args[0];
    const entries = [];
    const push = (alias, value, node) => {
      const usage = {
        kind,
        alias,
        line: node.loc.start.line,
        namespace: namespace?.replace(/\/$/, "") || null,
        node,
      };
      if (namespaceRef && !usage.namespace) usage.namespace_ref = namespaceRef;
      const str = literalString(value);
      if (str) usage.key = helper.helper.startsWith("map") && helper.helper.endsWith("Fields") ? str.split(/[.[]/)[0] : str;
      else if (kind === "state" && functionValue(value)) {
        const fn = functionValue(value);
        const param = fn.params[0]?.type === "Identifier" ? fn.params[0].name : null;
        const body = fn.body.type === "BlockStatement" ? null : fn.body;
        const chain = body && ["MemberExpression", "OptionalMemberExpression"].includes(body.type) ? memberChain(body) : null;
        if (param && chain?.[0] === param) usage.path = chain.slice(1);
      }
      if (usage.key || usage.path) entries.push(usage);
    };
    if (map?.type === "ArrayExpression")
      map.elements.forEach((e) => {
        const s = literalString(e);
        if (s) push(s.split("/").at(-1), e, e);
      });
    if (map?.type === "ObjectExpression")
      map.properties.forEach((p) => {
        const alias = p.key && keyName(p);
        if (alias) push(alias, p.type === "ObjectMethod" ? p : p.value, p);
      });
    // vuex-map-fields reads every field through the module's `getField` getter.
    if (entries.length && helper.helper.endsWith("Fields"))
      entries.push({ ...entries[0], kind: "getter", key: "getField", alias: undefined, path: undefined });
    return entries;
  }

  enclosingDecl(path) {
    let current = path;
    while (current) {
      const key = this.declOf.get(current.node);
      if (key) return key;
      current = current.parentPath;
    }
    return null;
  }

  localModuleFor(from) {
    if (!from) return null;
    const sections = this.vuexSections.filter(({ key }) => from.startsWith(`${key}.`)).sort((a, b) => b.key.length - a.key.length);
    return sections[0]?.module || null;
  }

  isComponentContext(from) {
    if (this.isVue) return true;
    return this.facts.options.some((o) => from && (from === o.key || from.startsWith(`${o.key}.`)));
  }

  thisMemberTarget(name, from) {
    if (name.startsWith("$")) return null;
    if (name.startsWith("#")) name = name.slice(1);
    if (from && this.isComponentContext(from)) {
      const owner = this.facts.options.find((o) => from === o.key || from.startsWith(`${o.key}.`)) || this.componentOptions;
      const local = owner?.members[name] ?? (this.isVue ? this.componentOptions?.members[name] : null);
      if (!local && name.startsWith("_")) return null;
      return local ? { decl: local } : { this_member: name, options: owner?.key ?? "default" };
    }
    const classKey = from?.split(".")[0];
    const classDecl = this.facts.decls.find((d) => d.key === classKey && d.kind === "class");
    if (classDecl && this.declKeys.has(`${classKey}.${name}`)) return { decl: `${classKey}.${name}` };
    const sibling = from?.includes(".") && `${from.slice(0, from.lastIndexOf("."))}.${name}`;
    return sibling && this.declKeys.has(sibling) ? { decl: sibling } : null;
  }

  visitors() {
    const self = this;
    return {
      ReferencedIdentifier(path) {
        if (path.parentPath.isTSTypeReference() || path.findParent((p) => p.isTSType?.() || p.isTSTypeAnnotation?.())) return;
        const { node, parent } = path;
        const binding = path.scope.getBinding(node.name);
        const from = self.enclosingDecl(path);
        const line = node.loc?.start.line;
        if (!binding) {
          if (isCallee(parent, node) && !self.handled.has(parent))
            self.facts.addRef(from, { global: node.name }, parent.type === "NewExpression" ? "new" : "call", line);
          return;
        }
        if (binding.kind === "module") {
          const isMember =
            (parent.type === "MemberExpression" || parent.type === "OptionalMemberExpression") &&
            parent.object === node &&
            !parent.computed;
          const target = isMember ? { import: node.name, member: parent.property.name } : { import: node.name };
          const callNode = isMember ? parent : node;
          const grand = isMember ? path.parentPath.parent : parent;
          const kind = isCallee(grand, callNode) ? (grand.type === "NewExpression" ? "new" : "call") : "ref";
          self.facts.addRef(from, target, kind, line);
          if (picksByKey(grand, callNode)) self.facts.indexed.push(target);
          return;
        }
        const destructured = binding.path.isVariableDeclarator() && binding.path.node.id.type !== "Identifier";
        const key = destructured ? (self.declKeys.has(node.name) ? node.name : null) : self.declOf.get(binding.path.node);
        if (!key || key === from) return;
        if (key === self.propsVar && !(isMemberExpression(parent) && parent.object === node && !parent.computed))
          self.passesAllProps = { from, line };
        const member = isMemberExpression(parent) && parent.object === node && !parent.computed && `${key}.${parent.property.name}`;
        if (member && self.declKeys.has(member) && member !== from)
          self.facts.addRef(from, { decl: member }, isCallee(path.parentPath.parent, parent) ? "call" : "ref", line);
        self.facts.addRef(from, { decl: key }, isCallee(parent, node) ? (parent.type === "NewExpression" ? "new" : "call") : "ref", line);
        if (picksByKey(parent, node)) self.facts.indexed.push({ decl: key });
        if (member && picksByKey(path.parentPath.parent, parent)) self.facts.indexed.push({ decl: member });
      },
      ObjectPattern(path) {
        if (path.listKey !== "params" || path.key !== 0) return;
        const from = self.enclosingDecl(path);
        const localModule = self.localModuleFor(from);
        for (const prop of path.node.properties) {
          if (prop.type !== "ObjectProperty" || keyName(prop) !== "getters" || prop.value.type !== "ObjectPattern") continue;
          for (const getter of prop.value.properties) {
            const key = getter.type === "ObjectProperty" ? keyName(getter) : null;
            if (key)
              self.facts.vuex.usages.push({
                kind: "getter",
                key,
                local_module: localModule,
                contextual: !localModule && from ? true : undefined,
                line: getter.loc?.start.line,
                from,
              });
          }
        }
      },
      StringLiteral(path) {
        if (/^[a-z_][\w-]*(\.[\w-]+)+$/.test(path.node.value))
          self.facts.key_literals.push({ key: path.node.value, line: path.node.loc?.start.line, from: self.enclosingDecl(path) });
      },
      MemberExpression(path) {
        self.visitMember(path);
      },
      OptionalMemberExpression(path) {
        self.visitMember(path);
      },
      CallExpression(path) {
        self.visitCall(path);
      },
      OptionalCallExpression(path) {
        self.visitCall(path);
      },
      ObjectProperty(path) {
        self.visitModulesRegistration(path);
        if (self.isVue || keyName(path.node) !== "components" || path.node.value.type !== "ObjectExpression") return;
        if (self.optionNodes.has(path.parent)) return;
        for (const entry of path.node.value.properties) {
          const tag = entry.type === "ObjectProperty" ? keyName(entry) : null;
          const target = tag && self.valueTarget(entry.value);
          if (target)
            self.facts.globals.push({
              tag,
              target,
              line: entry.loc.start.line,
            });
        }
      },
    };
  }

  visitModulesRegistration(path) {
    if (keyName(path.node) !== "modules" || path.node.value.type !== "ObjectExpression") return;
    if (this.vuexModuleNodes.has(path.parent)) return;
    for (const entry of path.node.value.properties) {
      const entryKey = entry.type === "ObjectProperty" ? this.keyOf(entry) : null;
      if (!entryKey) continue;
      const naming = entryKey.ref ? { name_ref: entryKey.ref } : { name: entryKey.value };
      let target = this.valueTarget(entry.value);
      if (!target && entry.value.type === "ObjectExpression" && this.looksLikeVuexModule(entry.value)) {
        const key = `__store_L${entry.loc.start.line}.${entryKey.value ?? "computed"}`;
        this.collectVuexModule(entry.value, key);
        target = { decl: key };
      }
      if (target)
        this.facts.vuex.registrations.push({
          ...naming,
          target,
          line: entry.loc.start.line,
        });
    }
  }

  visitMember(path) {
    const { node, parent } = path;
    const from = this.enclosingDecl(path);
    const line = node.loc?.start.line;
    if ((node.object.type === "ThisExpression" || isThisAlias(path, node.object)) && !node.computed) {
      const name = node.property.name ?? (node.property.id?.name && `#${node.property.id.name}`);
      const target = name && this.thisMemberTarget(name, from);
      if (target) this.facts.addRef(from, target, isCallee(parent, node) ? "call" : "ref", line);
    }
    if (this.propsVar && node.object.type === "Identifier" && node.object.name === this.propsVar && !node.computed) {
      const binding = path.scope.getBinding(this.propsVar);
      if (binding?.scope === this.programScope) this.addPropRef(from, node.property.name, line);
    }
    const instanceOf = !node.computed && node.property.type === "Identifier" && this.instanceClassOf(path.get("object"));
    if (instanceOf && this.declKeys.has(`${instanceOf}.${node.property.name}`))
      this.facts.addRef(from, { decl: `${instanceOf}.${node.property.name}` }, isCallee(parent, node) ? "call" : "ref", line);
    if ((parent.type === "MemberExpression" || parent.type === "OptionalMemberExpression") && parent.object === node) return;
    if (isCallee(parent, node)) {
      const chain = memberChain(node);
      const read = ["getters", "rootGetters"].includes(chain.at(-2)) ? node : node.object;
      if (read.type === "MemberExpression" || read.type === "OptionalMemberExpression") this.recordStoreRead(read, from, line);
      return;
    }
    this.currentParent = parent;
    this.recordStoreRead(node, from, line);
    this.currentParent = null;
  }

  addPropRef(from, name, line) {
    const prop = this.propDecls.get(name);
    if (prop) this.facts.addRef(from, { decl: prop }, "ref", line);
  }

  // `new Foo(...).bar` and `const foo = new Foo(...); foo.bar` resolve to Foo.bar.
  instanceClassOf(objectPath) {
    let created = objectPath.node;
    if (created.type === "Identifier") {
      const binding = objectPath.scope.getBinding(created.name);
      if (!binding?.path.isVariableDeclarator() || binding.path.node.id.type !== "Identifier") return null;
      const assigned = [
        binding.path.node.init,
        ...binding.constantViolations.map((v) => (v.isAssignmentExpression({ operator: "=" }) ? v.node.right : undefined)),
      ];
      const creations = assigned.filter((value) => value && !(value.type === "NullLiteral"));
      if (
        creations.length === 0 ||
        creations.some(
          (value) => value.type !== "NewExpression" || value.callee.type !== "Identifier" || value.callee.name !== creations[0].callee?.name
        )
      )
        return null;
      created = creations[0];
    }
    if (created?.type !== "NewExpression" || created.callee.type !== "Identifier") return null;
    const classBinding = objectPath.scope.getBinding(created.callee.name);
    const key = classBinding && this.declOf.get(classBinding.path.node);
    return key && this.facts.decls.some((d) => d.key === key && d.kind === "class") ? key : null;
  }

  recordStoreRead(node, from, line) {
    const chain = memberChain(node);
    const localModule = this.localModuleFor(from);
    const gettersAt = chain.findIndex((p, i) => (p === "getters" || p === "rootGetters") && i < chain.length - 1);
    if (gettersAt >= 0) {
      const base = chain.slice(0, gettersAt);
      const isLocal = chain[gettersAt] === "getters" && (base.length === 0 || ["context", "ctx"].includes(base[0]));
      const isStore = !isLocal && base.length > 0 && !["?", "[]"].includes(base[0]);
      const key = chain[gettersAt + 1];
      if (key === "[]") {
        let member = node;
        for (let i = chain.length - 1; i > gettersAt + 1; i--) member = member.object;
        const tail =
          member.property?.type === "TemplateLiteral" && member.property.expressions.length
            ? member.property.quasis.at(-1).value.cooked
            : "";
        const suffix = /^\/([\w$]+)$/.exec(tail.replace(/^.*\//, "/"))?.[1];
        if (suffix) this.facts.vuex.usages.push({ kind: "getter", suffix, line, from });
        return;
      }
      if (isStore || chain[gettersAt] === "rootGetters" || isLocal) {
        this.facts.vuex.usages.push({
          kind: "getter",
          key,
          local_module: isLocal ? localModule : null,
          contextual: isLocal && !localModule && from ? true : undefined,
          line,
          from,
        });
      }
      return;
    }
    const stateAt = chain.findIndex((p, i) => (p === "state" || p === "rootState") && i < chain.length - 1);
    if (stateAt < 0) return;
    const base = chain.slice(0, stateAt);
    const isLocal = chain[stateAt] === "state" && (base.length === 0 || ["context", "ctx"].includes(base[0]));
    const isStore = !isLocal && (base.includes("$store") || ["store", "proxy"].includes(base.at(-1)));
    if (!isStore && chain[stateAt] !== "rootState" && !(isLocal && (localModule || from))) return;
    const statePath = chain.slice(stateAt + 1);
    const cut = statePath.indexOf("[]");
    this.facts.vuex.usages.push({
      kind: "state",
      path: cut >= 0 ? statePath.slice(0, cut) : statePath,
      local_module: isLocal ? localModule : null,
      contextual: isLocal && !localModule ? true : undefined,
      write: this.isAssignmentTarget(node) || undefined,
      line,
      from,
    });
  }

  isAssignmentTarget(node) {
    return this.currentParent?.type === "AssignmentExpression" && this.currentParent.left === node;
  }

  visitCall(path) {
    const { node } = path;
    if (this.handled.has(node)) return;
    const from = this.enclosingDecl(path);
    const line = node.loc?.start.line;
    const chain = memberChain(node.callee);
    const last = chain.at(-1);
    if (chain.length === 4 && chain[1] === "$refs" && (chain[0] === "this" || isThisAlias(path, { type: "Identifier", name: chain[0] }))) {
      this.facts.ref_calls.push({
        ref: chain[2],
        method: chain[3],
        from,
        line,
      });
    }
    const args = node.arguments;
    const binding = node.callee.type === "Identifier" ? path.scope.getBinding(node.callee.name) : null;

    const helper0 = this.routeHelper(node);
    if (helper0) this.facts.routes.push({ helper: helper0, line, from });
    if (
      this.recordSpecialCall({
        node,
        chain,
        last,
        args,
        from,
        line,
        binding,
        scope: path.scope,
        localModule: this.localModuleFor(from),
      })
    )
      return;

    const helper = this.helperFor(node.callee);
    if (helper) {
      this.handled.add(node);
      for (const usage of this.mappedEntries(node, helper)) {
        delete usage.node;
        this.facts.vuex.usages.push({ ...usage, from });
      }
      return;
    }

    const callee = node.callee;
    if ((callee.type === "MemberExpression" || callee.type === "OptionalMemberExpression") && !callee.computed) {
      const objectBinding = callee.object.type === "Identifier" ? path.scope.getBinding(callee.object.name) : null;
      if (callee.object.type === "ThisExpression" || objectBinding?.kind === "module" || isThisAlias(path, callee.object)) return;
      if (objectBinding && this.declOf.has(objectBinding.path.node)) {
        const base = this.declOf.get(objectBinding.path.node);
        if (this.declKeys.has(`${base}.${last}`)) {
          this.facts.addRef(from, { decl: `${base}.${last}` }, "call", line);
          return;
        }
      }
      if (last && last !== "[]" && last !== "?" && !BUILTIN_METHODS.has(last) && !last.startsWith("$"))
        this.facts.addRef(from, { unresolved: last }, "call", line);
    }
  }

  // A function that forwards its first parameter as the key to a translation function is itself one.
  // Every key a translation call can receive: both arms of `a ? "x" : "y"` / `x || "y"`, and template
  // literals with constant parts resolved (`${NS}.title`) and the rest as `*`.
  i18nKeys(node, scope) {
    if (!node) return [];
    if (node.type === "ConditionalExpression") return [...this.i18nKeys(node.consequent, scope), ...this.i18nKeys(node.alternate, scope)];
    if (node.type === "LogicalExpression") return [...this.i18nKeys(node.left, scope), ...this.i18nKeys(node.right, scope)];
    if (node.type === "TemplateLiteral") {
      return [
        node.quasis
          .map(
            (q, i) =>
              q.value.cooked + (node.expressions[i] ? this.stringValue(node.expressions[i], scope || this.programScope)?.value ?? "*" : "")
          )
          .join(""),
      ];
    }
    const pattern = stringPattern(node);
    return pattern ? [pattern.replace(/:param/g, "*")] : [];
  }

  recordI18nWrapper(arg, scope) {
    const fn = scope?.getFunctionParent?.()?.path;
    const param = fn?.node.params[0]?.type === "Identifier" ? fn.node.params[0].name : null;
    if (!param) return;
    let prefix = "";
    let suffix = "";
    if (arg.type === "TemplateLiteral" && arg.expressions.filter((e) => e.name === param).length === 1) {
      const parts = [];
      for (const [i, quasi] of arg.quasis.entries()) {
        parts.push(quasi.value.cooked);
        const expr = arg.expressions[i];
        if (!expr) continue;
        if (expr.name === param) parts.push(null);
        else {
          const value = this.stringValue(expr, scope)?.value;
          if (value == null) return;
          parts.push(value);
        }
      }
      const at = parts.indexOf(null);
      prefix = parts.slice(0, at).join("");
      suffix = parts.slice(at + 1).join("");
    } else if (arg.type !== "Identifier" || arg.name !== param) return;
    const parent = fn.parent;
    const holder = fn.node.type === "ObjectMethod" ? fn.node : parent;
    const name =
      fn.node.id?.name ??
      (parent.type === "VariableDeclarator" ? parent.id.name : null) ??
      (parent.type === "AssignmentExpression" ? memberChain(parent.left).at(-1) : null) ??
      (["ObjectProperty", "ObjectMethod"].includes(holder.type) ? propName(holder.key) : null);
    if (name) this.facts.i18n_wrappers.push({ name, prefix, suffix });
  }

  recordSpecialCall({ node, chain, last, args, from, line, binding, scope = null, localModule, template = false }) {
    const declared = binding?.path.node;
    const localFunction =
      chain.length === 1 &&
      (declared?.type === "FunctionDeclaration" || /Function/.test(declared?.type === "VariableDeclarator" ? declared.init?.type : ""));
    if (I18N_FUNCTIONS.has(last) && !localFunction && args[0]) this.recordI18nWrapper(args[0], scope);
    if (
      (!I18N_FUNCTIONS.has(last) || localFunction) &&
      (chain.length === 1 || (chain.length === 2 && ["window", "this"].includes(chain[0])))
    ) {
      const key = literalString(args[0]);
      if (key && (localFunction ? /^[A-Za-z_][\w-]*(\.[\w-]+)*$/ : /^[A-Za-z_][\w-]*(\.[\w-]+)+$/).test(key))
        this.facts.i18n_candidates.push({ fn: last, key, line, from });
    }
    if (I18N_FUNCTIONS.has(last) && !localFunction && args.length) {
      const bareT = chain.length === 1 && (last === "t" || last === "tc");
      const keys = this.i18nKeys(args[0], scope).filter((key) => /^[\w$*-]+(\.[\w$*-]+)*$/.test(key) && (!bareT || key.includes(".")));
      if (
        keys.length &&
        (chain.length === 1 ||
          last.startsWith("$") ||
          ["this", "i18n", "window", "vm", "$i18n", "self", "_vm", "app", "context"].includes(chain[0]) ||
          chain.includes("$i18n"))
      ) {
        for (const key of keys) this.facts.i18n.push({ key, dynamic: key.includes("*"), line, from });
        return true;
      }
    }
    if (
      last === "$emit" ||
      (chain.length === 1 && this.emitVars.has(last)) ||
      (chain.length === 2 && last === "emit" && ["ctx", "context"].includes(chain[0]))
    ) {
      const name = literalString(args[0]);
      if (name) (this.emitted ||= []).push({ name, line, from });
      return true;
    }
    const fetchMethod = this.fetchMethodFor(chain, last, binding, args, template);
    if (fetchMethod) {
      const info = this.urlInfo(args[0], scope);
      this.facts.fetches.push({
        method: fetchMethod.method,
        client: fetchMethod.client,
        ...(info || { url: null, dynamic: true }),
        line,
        from,
      });
      return false;
    }
    if ((last === "dispatch" || last === "commit") && args.length) {
      const base = chain.slice(0, -1);
      const isContext = base.length === 0 || ["context", "ctx"].includes(base[0]);
      const isStore = !isContext && !["?", "[]"].includes(base[0]);
      const keyInfo = this.stringValue(args[0], scope || this.programScope);
      const key = keyInfo?.value ?? null;
      if (keyInfo?.ref && (isStore || isContext)) {
        this.facts.vuex.usages.push({
          kind: last === "dispatch" ? "action" : "mutation",
          key_ref: keyInfo.ref,
          local_module: !isStore ? localModule : null,
          line,
          from,
        });
        return true;
      }
      const tail = args[0]?.type === "TemplateLiteral" && args[0].expressions.length ? args[0].quasis.at(-1).value.cooked : null;
      const suffix = tail && /^\/?([\w$]+)$/.exec(tail.replace(/^.*\//, "/"))?.[1];
      if (!key && suffix && tail.includes("/") && (isStore || isContext)) {
        this.facts.vuex.usages.push({
          kind: last === "dispatch" ? "action" : "mutation",
          suffix,
          line,
          from,
        });
        return true;
      }
      if (key && (isStore || isContext)) {
        const root =
          args[2]?.type === "ObjectExpression" && args[2].properties.some((p) => keyName(p) === "root" && p.value?.value === true);
        const local = !isStore && !root;
        this.facts.vuex.usages.push({
          kind: last === "dispatch" ? "action" : "mutation",
          key,
          local_module: local ? localModule : null,
          contextual: local && !localModule && !template && from ? true : undefined,
          line,
          from,
        });
        return true;
      }
    }
    if (last === "registerModule" && args.length >= 2) {
      const name = literalString(args[0]) ?? (args[0]?.type === "ArrayExpression" ? args[0].elements.map(literalString).join("/") : null);
      const target = this.valueTarget(args[1]);
      if (name && target) this.facts.vuex.registrations.push({ name, target, line });
      return true;
    }
    if (chain.join(".") === "Vue.component" && args.length >= 2) {
      const tag = literalString(args[0]);
      const target = this.valueTarget(args[1]);
      if (tag && target && !this.facts.globals.some((g) => g.line === line)) this.facts.globals.push({ tag, target, line });
      return false;
    }
    if (chain.length === 1 && ["defineProps", "withDefaults"].includes(last)) {
      const call = last === "withDefaults" ? args[0] : node;
      this.collectDefineProps(call);
      return false;
    }
    if (chain.length === 1 && last === "defineEmits") {
      for (const [name, n] of this.stringsOrKeys(node.arguments[0])) (this.declaredEmits ||= []).push({ name, line: n.loc.start.line });
      const typeParams = node.typeParameters?.params?.[0];
      for (const member of typeParams?.members || []) {
        const lit = member.parameters?.[0]?.typeAnnotation?.typeAnnotation?.literal;
        if (lit?.value)
          (this.declaredEmits ||= []).push({
            name: lit.value,
            line: member.loc.start.line,
          });
      }
      return false;
    }
    if (node.callee.type === "Import") {
      const spec = literalString(args[0]);
      if (spec)
        this.facts.imports.push({
          source: spec,
          specifiers: [],
          line,
          dynamic: true,
        });
      return true;
    }
    return false;
  }

  collectDefineProps(call) {
    if (!call) return;
    const add = (name, n) => {
      (this.setupProps ||= []).push({ name, line: n.loc.start.line });
      if (!this.declKeys.has(name)) this.addDecl(name, name, "variable", n, null, { section: "props" });
      this.propDecls.set(name, name);
      this.propDecls.set(toCamel(name), name);
    };
    this.stringsOrKeys(call.arguments?.[0]).forEach(([name, n]) => add(name, n));
    for (const member of call.typeParameters?.params?.[0]?.members || []) {
      const name = member.key && propName(member.key);
      if (name) add(name, member);
    }
  }

  fetchMethodFor(chain, last, binding, args, template) {
    if (chain.length === 1 && binding?.kind === "module" && this.httpLocals.has(last)) return this.httpLocals.get(last);
    const global = chain.slice(0, -1).find((part) => part.startsWith("$"));
    if (global && HTTP_METHODS[last]) return { method: HTTP_METHODS[last], client: global };
    if (chain.length === 2 && this.httpNamespaces.has(chain[0]) && HTTP_METHODS[last])
      return { method: HTTP_METHODS[last], client: this.httpNamespaces.get(chain[0]) };
    if (chain.length === 1 && last === "fetch" && !binding && !template) {
      const opts = args[1]?.type === "ObjectExpression" ? args[1] : null;
      const method = literalString(opts?.properties.find((p) => keyName(p) === "method")?.value);
      return { method: (method || "GET").toUpperCase() };
    }
    return null;
  }
}

class TemplateExtractor {
  constructor(facts, script, { content, startLine }) {
    this.facts = facts;
    this.script = script;
    // Vue 2's compiler reads only the first of several top-level elements.
    this.content = `<div>${content}</div>`;
    this.startLine = startLine;
    this.tags = [];
  }

  run() {
    const result = sfc.compileTemplate({
      source: this.content,
      filename: this.facts.file,
      isTS: true,
      compilerOptions: { outputSourceRange: true },
    });
    (result.errors || []).slice(0, 3).forEach((e) => this.facts.errors.push(`template: ${String(e.msg || e).slice(0, 200)}`));
    if (result.ast) this.walkElement(result.ast, new Set(), this.startLine);
    return this;
  }

  lineOf(offset, fallback) {
    return typeof offset === "number" ? this.startLine + lineAt(this.content, offset) - 1 : fallback;
  }

  walkElement(el, locals, fallbackLine) {
    if (!el) return;
    if (el.type === 2 || el.type === 3) {
      for (const token of el.tokens || [])
        if (token["@binding"]) this.expression(token["@binding"], locals, this.lineOf(el.start, fallbackLine));
      return;
    }
    if (el.type !== 1) return;
    const line = this.lineOf(el.start, fallbackLine);
    const scoped = new Set(locals);
    if (el.alias) [el.alias, el.iterator1, el.iterator2].filter(Boolean).forEach((n) => this.paramNames(n).forEach((x) => scoped.add(x)));
    if (el.slotScope && el.slotScope !== "_empty_") this.paramNames(el.slotScope).forEach((x) => scoped.add(x));

    const usage = this.componentUsage(el, line);
    for (const [rawName, value] of Object.entries(el.attrsMap || {})) {
      const attrLine = this.lineOf(el.rawAttrsMap?.[rawName]?.start, line);
      const isDirective = /^(:|@|#|v-)/.test(rawName);
      if (isDirective && value) {
        if (rawName === "v-for")
          this.expression(
            value
              .split(/\s+(?:in|of)\s+/)
              .slice(1)
              .join(" in "),
            locals,
            attrLine
          );
        else if (rawName.startsWith("v-slot") || rawName.startsWith("#") || rawName === "slot-scope" || rawName === "scope") continue;
        else if (rawName.startsWith("@") || rawName.startsWith("v-on:")) this.expression(value, scoped, attrLine, true);
        else this.expression(value, scoped, attrLine);
      }
      if (usage) this.recordUsageAttr(usage, rawName, value, scoped);
    }
    if (usage) this.tags.push(usage);
    (el.children || []).forEach((c) => this.walkElement(c, scoped, line));
    (el.ifConditions || []).slice(1).forEach((c) => this.walkElement(c.block, locals, line));
    Object.values(el.scopedSlots || {}).forEach((c) => this.walkElement(c, scoped, line));
  }

  paramNames(text) {
    try {
      const fn = babel.parseExpression(`(${text}) => 0`, {
        plugins: ["typescript"],
      });
      return fn.params.flatMap((p) => patternNames(p));
    } catch {
      return [];
    }
  }

  componentUsage(el, line) {
    const tag = el.tag;
    if (tag === "component") {
      const is = el.attrsMap[":is"] || el.attrsMap["v-bind:is"];
      if (is && /^[A-Za-z_$][\w$]*$/.test(is) && this.script.isTemplateVisibleComponent(is))
        return { tag: is, dynamic_is: true, line, props: [], events: [] };
      return null;
    }
    if (["template", "slot", "transition", "transition-group", "keep-alive"].includes(tag)) return null;
    const registered = this.script.isTemplateVisibleComponent(tag);
    if (!registered && (SVG_TAGS.has(tag) || (!tag.includes("-") && !/[A-Z]/.test(tag)))) return null;
    return { tag, line, props: [], events: [] };
  }

  recordUsageAttr(usage, rawName, value, locals) {
    if (rawName === "ref") {
      usage.ref = value;
      return;
    }
    if (rawName.startsWith("@") || rawName.startsWith("v-on:")) {
      const event = rawName.replace(/^(@|v-on:)/, "").split(".")[0];
      usage.events.push({
        name: event,
        handler: this.handlerName(value, locals),
        native: rawName.includes(".native"),
      });
      return;
    }
    if (rawName === "v-model") {
      usage.props.push("value");
      usage.events.push({ name: "input", handler: null, via: "v-model" });
      return;
    }
    if (rawName === "v-bind" || rawName === ":") {
      usage.props.push("*");
      return;
    }
    if (rawName.startsWith("v-") && !rawName.startsWith("v-bind:")) return;
    if (rawName.startsWith("#")) return;
    const parts = rawName.replace(/^(:|v-bind:)/, "").split(".");
    const name = parts[0];
    if (NON_PROP_ATTRS.has(name) || name.startsWith("data-") || name.startsWith("aria-")) return;
    usage.props.push(name);
    if (parts.includes("sync")) usage.events.push({ name: `update:${name}`, handler: null, via: "sync" });
  }

  handlerName(value, locals) {
    if (!value) return null;
    try {
      const expr = babel.parseExpression(value, { plugins: ["typescript"] });
      const target = expr.type === "CallExpression" ? expr.callee : expr;
      const chain = ["Identifier", "MemberExpression"].includes(target.type) ? memberChain(target) : null;
      if (!chain || locals.has(chain[0])) return null;
      return chain[0] === "this" ? chain[1] : chain.length === 1 ? chain[0] : null;
    } catch {
      return null;
    }
  }

  expression(text, locals, line, isHandler = false) {
    let ast;
    try {
      ast = babel.parseExpression(text, { plugins: ["typescript"] });
    } catch {
      if (!isHandler) return;
      try {
        ast = babel.parse(text, {
          errorRecovery: true,
          plugins: ["typescript"],
        }).program;
      } catch {
        return;
      }
    }
    walkNode(ast, null, (node, parent, scope) => this.visitTemplateExpression(node, parent, scope, line), locals);
  }

  visitTemplateExpression(node, parent, scope, line) {
    if (node.type === "CallExpression" || node.type === "OptionalCallExpression") {
      const chain = memberChain(node.callee);
      const handled = this.script.recordSpecialCall({
        node,
        chain,
        last: chain.at(-1),
        args: node.arguments,
        from: "#template",
        line,
        binding: null,
        localModule: null,
        template: true,
      });
      if (handled) {
        node.arguments.forEach((a) => walkNode(a, node, (n, p, s) => this.visitTemplateExpression(n, p, s, line), scope));
        return false;
      }
    }
    return this.visitTemplateNode(node, parent, scope, line);
  }

  visitTemplateNode(node, parent, scope, line) {
    if (node.type === "MemberExpression" && !node.computed && parent?.type !== "MemberExpression") {
      const chain = memberChain(node);
      if (chain[0] === "$store") this.script.recordStoreRead(node, "#template", line);
      if (chain[0] === "this") this.useName(chain[1], chain.length === 2 && isCallee(parent, node), line);
      const setup = this.script.setup;
      if (setup?.propsVar && chain[0] === setup.propsVar) setup.addPropRef("#template", chain[1], line);
    }
    if (node.type !== "Identifier" || !isReferencePosition(node, parent)) return;
    const name = node.name;
    if (scope.has(name) || TEMPLATE_GLOBALS.has(name) || name.startsWith("$") || name === "_") return;
    this.useName(name, isCallee(parent, node), line);
  }

  useName(name, called, line) {
    if (!name || name.startsWith("$")) return;
    const target = this.script.templateTarget(name);
    if (target) this.facts.addRef("#template", target, called ? "call" : "ref", line);
  }
}

class VueFile {
  constructor(facts, source) {
    this.facts = facts;
    this.source = source;
    this.scripts = [];
  }

  run() {
    const descriptor = sfc.parse({
      source: this.source,
      filename: this.facts.file,
    });
    for (const block of [descriptor.script, descriptor.scriptSetup].filter(Boolean)) {
      const startLine = lineAt(this.source, block.start);
      const lang = block.attrs?.lang || block.lang;
      const extractor = new ScriptExtractor(this.facts, {
        source: block.content,
        startLine,
        ts: lang === "ts" || lang === "tsx",
        isVue: true,
        setup: block === descriptor.scriptSetup,
      });
      this.facts.lang = lang || "js";
      try {
        extractor.run();
      } catch (e) {
        this.facts.errors.push(`script: ${String(e.message).slice(0, 300)}`);
      }
      this.scripts.push(extractor);
    }
    const view = this.templateView();
    let template = null;
    if (descriptor.template?.content && !descriptor.template.attrs?.src) {
      template = new TemplateExtractor(this.facts, view, {
        content: descriptor.template.content,
        startLine: lineAt(this.source, descriptor.template.start),
      });
      try {
        template.run();
      } catch (e) {
        this.facts.errors.push(`template: ${String(e.message).slice(0, 300)}`);
      }
    }
    this.facts.component = this.componentFacts(template, !!descriptor.scriptSetup);
  }

  templateView() {
    const scripts = this.scripts;
    const setup = scripts.find((s) => s.setup);
    const options = scripts.map((s) => s.componentOptions).find(Boolean);
    const view = {
      isVue: true,
      setup,
      recordSpecialCall: (args) => (setup || scripts[0] || this.fallbackScript()).recordSpecialCall(args),
      recordStoreRead: (node, from, line) => (setup || scripts[0] || this.fallbackScript()).recordStoreRead(node, from, line),
      templateTarget: (name) => {
        if (setup) {
          const target = setup.bindingTarget(name);
          if (target) return target;
          if (setup.propDecls.has(name)) return { decl: setup.propDecls.get(name) };
        }
        const member = options?.members[name];
        if (member) return { decl: member };
        return options || !setup ? { this_member: name, options: "default" } : null;
      },
      isTemplateVisibleComponent: (tag) => {
        const pascal = toPascal(tag);
        if (setup && (setup.programScope?.getBinding(tag)?.kind === "module" || setup.programScope?.getBinding(pascal)?.kind === "module"))
          return true;
        return (options?.components || []).some((c) => c.tag === tag || toPascal(c.tag) === pascal);
      },
    };
    return view;
  }

  fallbackScript() {
    this.fallback ||= new ScriptExtractor(this.facts, {
      source: "",
      startLine: 1,
      isVue: true,
    });
    return this.fallback;
  }

  componentFacts(template, hasSetup) {
    const scripts = this.fallback ? [...this.scripts, this.fallback] : this.scripts;
    const setup = scripts.find((s) => s.setup);
    const options = scripts.map((s) => s.componentOptions).find(Boolean);
    const emitted = scripts.flatMap((s) => s.emitted || []);
    const setupImports = [];
    if (setup) {
      for (const imp of this.facts.imports) {
        for (const spec of imp.specifiers)
          setupImports.push({
            tag: spec.local,
            target: { import: spec.local },
            line: imp.line,
          });
      }
    }
    return {
      name: options?.name || null,
      setup: hasSetup,
      props: [...(options?.props || []), ...(setup?.setupProps || [])],
      emits: [...(options?.emits || []), ...(setup?.declaredEmits || [])],
      emitted,
      components: [...(options?.components || []), ...setupImports],
      mixins: options?.mixins || [],
      extends: options?.extends || null,
      tags: template?.tags || [],
    };
  }
}

function isMemberExpression(node) {
  return node?.type === "MemberExpression" || node?.type === "OptionalMemberExpression";
}

function toCamel(name) {
  return name.replace(/-(\w)/g, (_, c) => c.toUpperCase());
}

function toPascal(tag) {
  return tag.replace(/(^|-)(\w)/g, (_, __, c) => c.toUpperCase());
}

function extractFile(rel) {
  const facts = new FileFacts(rel);
  let source;
  try {
    source = readFileSync(path.join(root, rel), "utf8");
  } catch (e) {
    facts.errors.push(`read: ${e.message}`);
    return facts;
  }
  try {
    if (rel.endsWith(".vue")) new VueFile(facts, source).run();
    else {
      const extractor = new ScriptExtractor(facts, {
        source,
        startLine: 1,
        ts: /\.[mc]?tsx?$/.test(rel),
        isVue: false,
        setup: false,
      }).run();
      if (extractor.emitted?.length) facts.emitted = extractor.emitted;
    }
  } catch (e) {
    facts.errors.push(String(process.env.CG_DEBUG ? e.stack : e.message).slice(0, 600));
  }
  return facts;
}

for (const rel of readFileList()) {
  process.stdout.write(JSON.stringify(extractFile(rel)) + "\n");
}
