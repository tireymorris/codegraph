# codegraph

A better primitive for coding agents than text search: a graph of how a Rails codebase connects.

Agents usually learn a codebase by grepping, reading and grepping again. But grep finds text, not meaning. It can't follow a route helper to its controller, see a method Rails generates, or tell one model's `status` from another's, and an empty result doesn't say whether nothing uses the code or grep couldn't see the link. codegraph works out those connections ahead of time, so "what uses this?", "how does A reach B?" and "what could this change break?" each take one call. Grep is still the right tool for exact text.

## What it covers

Ruby/Rails and JS/TS, with Vue 2 and JSX, served read-only over MCP. Not read: Haml and Slim templates, `db/structure.sql`, engines outside `app` and `lib`. App conventions are inferred from the code rather than configured: service-style base classes (`def self.call = new.call` → the hook a subclass overrides), HTTP client modules (any module exporting two or more HTTP verbs, or a known HTTP package), js-routes imports, and translation wrappers (functions that forward their first argument to `t`).

## Setup

Requires Ruby 3.4 and Node 24.

```
bundle install
npm install
```

## Usage

Run from the target app's root, or set `CODEGRAPH_ROOT`:

```
exe/codegraph index          # build/refresh the graph (incremental; cache in <root>/tmp/codegraph)
exe/codegraph stats
exe/codegraph mcp            # stdio MCP server
exe/codegraph query <tool> key=value…
```

Register with Claude Code (from the target app's root): `claude mcp add codegraph -- /path/to/codegraph/exe/codegraph mcp`

The server loads `tmp/codegraph/graph.bin` (~2s) and rebuilds (~20s; per-file facts are cached by content) when a watched file changes.

## Tools

| tool                | answers                                                                                                                                                                                                                 |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `search`            | find nodes by name/id fragment, optional `kind`                                                                                                                                                                         |
| `describe`          | locations, props, ancestors (MRO), edge counts                                                                                                                                                                          |
| `references`        | who uses X (callers, routes, renders, importers…) with confidence; works on whole files and Vuex modules; `include_name_only` adds untyped same-name call sites                                                         |
| `outgoing`          | what X uses                                                                                                                                                                                                             |
| `hierarchy`         | ancestors / descendants / includers of a class, overrides of a method, what contains anything else and what it contains                                                                                                 |
| `members`           | methods incl. Rails-generated ones (associations, columns, scopes, enums, delegates), table columns, Vuex entries, definitions in a file; `inherited`                                                                   |
| `traverse`          | BFS along chosen edge types, in or out                                                                                                                                                                                  |
| `path`              | shortest path between two nodes                                                                                                                                                                                         |
| `impact`            | transitive dependents grouped by kind (specs, routes, views, components…)                                                                                                                                               |
| `unused`            | dead-code candidates of any kind (methods, components, columns, tables, files, i18n keys…), unreferenced vs name-matched only vs spec-only; `kind: "route"` lists routes to missing actions and routes nothing links to |
| `outline`           | definitions in a file                                                                                                                                                                                                   |
| `stats` / `reindex` |                                                                                                                                                                                                                         |

Call confidence: `exact` (self, constants, `new`), `inferred` (flow, return types, associations, factories, lets), `heuristic` (Rails naming — a `proposal` param/ivar/method is a `Proposal` — or a method name defined exactly once in the repo).

## Model

Node: `{ id:, kind:, name:, lang:, locations: [{ file:, line:, end_line: }], props: {} }`
Edge: `{ from:, to:, type:, file:, line:, props: {} }` — `file`/`line` are the site of the edge.

### Node ids and kinds

| kind                                                                       | id                                                                  | notes                                                                                                |
| -------------------------------------------------------------------------- | ------------------------------------------------------------------- | ---------------------------------------------------------------------------------------------------- |
| `module`, `class`                                                          | `rb:Foo::Bar`                                                       | reopened classes share one node with many locations                                                  |
| `method`                                                                   | `rb:Foo#bar` (instance), `rb:Foo.bar` (singleton)                   | `props.generated_by` for DSL-generated methods (association, column, scope, enum, attr, delegate, …) |
| `constant`                                                                 | `rb:Foo::BAR`                                                       |                                                                                                      |
| `external`                                                                 | `rb:ActiveRecord::Base`, `rb:ActiveRecord::Base.where`              | referenced but not defined in the repo                                                               |
| `table`, `column`                                                          | `db:proposals`, `db:proposals.title`                                | from `db/schema.rb`                                                                                  |
| `route`                                                                    | `route:GET /trips/:id(.:format)`                                    | `props.helper`, `props.controller`, `props.action`                                                   |
| `view`                                                                     | `view:app/views/trips/show.html.erb`                                | ERB templates and partials                                                                           |
| `factory`                                                                  | `factory:proposal`                                                  | FactoryBot; `uses_factory` from `create(:x)`, associations, parents                                  |
| `flag`                                                                     | `flag:magic_embed`                                                  | Flipper                                                                                              |
| `i18n_key`                                                                 | `i18n:trips.show.title`                                             | definitions from `config/locales` and `**/locales/*.json`; `props.defined`                           |
| `spec`                                                                     | `spec:spec/models/trip_spec.rb`                                     | RSpec files                                                                                          |
| `js_module`                                                                | `js:app/javascript/shared/http.js`                                  | `.js`, `.ts`, `.vue` (script part)                                                                   |
| `js_function`, `js_class`, `js_variable`                                   | `js:<path>#<name>` (top-level), `js:<path>#<outer>.<name>` (nested) |                                                                                                      |
| `vue_component`                                                            | `vue:<path>`                                                        | `props.props`, `props.emits`                                                                         |
| `vuex_module`, `vuex_state`, `vuex_getter`, `vuex_mutation`, `vuex_action` | `vuex:<namespace>/<name>`                                           |                                                                                                      |
| `package`                                                                  | `pkg:<npm name>`                                                    | bare imports                                                                                         |

### Edge types

Structure: `contains` (parent → child declaration), `inherits`, `includes`, `extends`, `prepends`, `overrides`, `alias_of`.

Ruby semantics: `calls` (`props.confidence`: `exact` | `inferred`), `calls_unresolved` (to `name:<method>`, `props.receiver` = inferred type or nil), `references` (constants), `instantiates`, `super`, `callback` (before_action/before_save/validate … → method), `association` (model → model, `props.macro`), `delegates_to`, `dispatches` (template-method hops like `Service.call` → the subclass's overridden hook, `perform_async` → `#perform`), `enqueues`, `reads_column`/`backed_by` (model → table), `routes_to` (route → controller action), `uses_route` (`*_path`/`*_url` → route), `renders` (action/view → view, view → partial), `uses_flag`, `translates`, `tests` (spec → subject), `builds` (factory → class), `uses_factory` (call site / association → factory). Translation keys resolve `scope:`, lazy `.key` lookups in views, controllers and mailers, interpolated keys (as `*` patterns) and app-defined wrapper helpers; dotted string literals equal to a defined key count as heuristic uses.

JS/Vue semantics: `imports` (module → module/package, `props.names`), `exports`, `references` (identifier → resolved binding), `calls`, `renders` (component → child component, `props.props` passed), `emits` (component → event name node `vue_event:<name>`), `listens` (parent → child, `props.event`, `props.handler`), `dispatches`/`commits`/`maps_getter` (→ vuex nodes), `fetches` (JS call site → route, via detected HTTP clients / `fetch` URL patterns), `mounts` (view → pack module via `vite_javascript_tag`).

### JS/Vue specifics

`js/extract.mjs` emits file-local facts (Babel scope analysis + `@vue/compiler-sfc` template AST); `Codegraph::JS::Indexer` caches them by content SHA in `tmp/codegraph/js/facts.bin` and `Codegraph::JS::Linker` resolves them across files.

- Options-API members (props/data/computed/methods/watch/hooks/mapped helpers) of a `.vue` file are flat decls: `js:<path>#<member>`; the component itself is `vue:<path>` (and is the `default` export). Template expressions are attributed to `vue:<path>`.
- Vuex ids carry the type because getters/actions/mutations share names: `vuex:action:<ns>/<name>`, `vuex:mutation:…`, `vuex:getter:…`, `vuex:state:<module path>/<field>`; registered modules are `vuex_module` `vuex:<module path>`. `props.defined: false` marks keys used but never defined. `implemented_by` links a vuex node to its JS function; `alias_of` links a `mapGetters`/`mapActions`/… member to it. State edges carry `props.write` for assignments.
- `route_helper:<name>` (kind `route_helper`, `_path`/`_url` stripped) — js-routes calls (`routes.foo_path()`, `uses_route`) and fetches whose URL comes from one (`fetches`, `props.http_method`). Literal URLs go to `url:<METHOD> <path>` with `${…}` → `:param`.
- Other placeholder kinds: `package`/`package_export` (`pkg:vue#ref`), `asset` (non-JS files, `props.missing` if absent), `vue_event:<name>`, `vue_tag:<tag>` (tag that resolves to no component), `name:<method>` (shared with Ruby for `calls_unresolved`).
- `listens` edges carry `event`/`handler`/`via` (`v-model`, `sync`); `renders` carries the passed `props` and `events`.
