# codegraph

A better primitive for coding agents than text search: a graph of how a codebase connects.

Agents usually learn a codebase by grepping, reading and grepping again. But grep finds text, not meaning. It can't follow a route to its handler, see a method a framework generates, or tell one model's `status` from another's, and an empty result doesn't say whether nothing uses the code or grep couldn't see the link. codegraph works out those connections ahead of time, so "what uses this?", "how does A reach B?" and "what could this change break?" each take one call. Grep is still the right tool for exact text.

## What it covers

| language               | frameworks                                                                                                                   |
| ---------------------- | ---------------------------------------------------------------------------------------------------------------------------- |
| Ruby                   | Rails (routes, models, callbacks, jobs, ERB, FactoryBot, Flipper, I18n)                                                      |
| JavaScript, TypeScript | React, Next.js, React Router, Remix, Vue, Vuex, Nuxt, Angular, Svelte, SvelteKit, Astro, Express, Fastify, Hono, Koa, NestJS |
|                        | Prisma, TypeORM, Drizzle                                                                                                     |
| Python                 | Django, Django REST framework, FastAPI, Flask, Flask-RESTful, SQLAlchemy, Celery                                             |
| Java, Kotlin, Scala    | Spring, JPA, JAX-RS, Ktor, Exposed, Play, Scalatra                                                                           |
| C#                     | ASP.NET (controllers, minimal APIs, Razor), FastEndpoints, Entity Framework                                                  |
| PHP                    | Laravel (Eloquent, Blade), Symfony, Doctrine, Twig                                                                           |
| Go                     | net/http, Chi, Gin, Echo, Fiber, GORM, xorm                                                                                  |
| Rust                   | axum, actix-web, Rocket, utoipa, Diesel                                                                                      |
| Elixir, Swift, Dart    | Phoenix and Ecto; Vapor and Fluent; Flutter with GoRouter                                                                    |
| Lua, C, C++            | the language only                                                                                                            |

Everything is served read-only over MCP. Languages can be mixed in one repo, and a `fetch("/orders")` in the browser links to the route that answers it. No compiler, build or network access is needed.

Not read: Sinatra and Grape routes, Haml and Slim templates, `db/structure.sql`, Rails engines outside `app` and `lib`, MyBatis XML, the prefix given to `rocket.mount`, and routes whose path is only known when the program runs.

In Rails apps, conventions are inferred from the code rather than configured: service-style base classes (`def self.call = new.call` → the hook a subclass overrides), HTTP client modules (any module exporting two or more HTTP verbs, or a known HTTP package), js-routes imports, and translation wrappers (functions that forward their first argument to `t`).

## How accurate it is

Compared with what each language's compiler-based indexer (SCIP) says about uses of a project's own functions:

| project                | language   | uses   | found | `exact` links that are right |
| ---------------------- | ---------- | ------ | ----- | ---------------------------- |
| immich (server)        | TypeScript | 20,265 | 99.3% | 100%                         |
| node-express-realworld | TypeScript | 98     | 100%  | 100%                         |
| django-oscar           | Python     | 3,346  | 99.7% | 100%                         |
| listmonk               | Go         | 2,944  | 99.2% | 100%                         |
| lemmy                  | Rust       | 1,668  | 99.4% | 100%                         |
| CleanArchitecture      | C#         | 335    | 98.8% | 100%                         |
| halo                   | Java       | 14,956 | 86.4% | 99.9%                        |

Those projects were used while building it. These had not been seen before, and are the numbers from the first run:

| project       | language   | uses   | found | `exact` links that are right |
| ------------- | ---------- | ------ | ----- | ---------------------------- |
| gotify        | Go         | 3,242  | 99.8% | 100%                         |
| healthchecks  | Python     | 2,795  | 99.5% | 100%                         |
| umami         | TypeScript | 10,178 | 99.4% | 100%                         |
| memos         | Go         | 18,519 | 99.3% | 100%                         |
| dispatch      | Python     | 4,971  | 98.4% | 100%                         |
| nest (`core`) | TypeScript | 2,805  | 92.9% | 99.4%                        |

Halo uses Lombok, so a use of a getter that Lombok writes counts as found when it links to the field. Most of what's missed there is lambdas and method references whose types come from libraries, and annotation arguments.

The other languages were checked by reading random samples from real projects, not against a compiler.

Routes were compared with a plain text count of route declarations in 21 real apps, among them Gitea, Zulip, Polar, Jellyfin, BookStack, Vaultwarden, Plausible and GitBucket: 5,333 of 5,369 were found (99.3%). Some of the rest only set a prefix; the real misses are mostly Scala that the parser can't read and Ktor paths built at runtime.

## Checking for regressions

`bin/benchmark` indexes public projects, each held at one commit, and compares the results with `benchmark/baseline.json`:

```
bin/benchmark                 # the 6 quick projects, a few seconds
bin/benchmark --full          # all 25, about a minute
bin/benchmark nest umami      # only these
bin/benchmark --full --update # accept the results as the new baseline
```

It fails when items, links or routes disappear, when fewer of the uses a compiler knows are found, when an `exact` link is wrong, when a tool crashes or tools disagree, or when indexing takes over 1.5 times as long (only a warning when `CI` is set). Links guessed from a name alone may go. The first run downloads the projects into `tmp/benchmark`, about 800 MB for the full set; nothing in them is run.

After `--update`, that machine can also name each item and link that went missing later. Elsewhere only the counts are compared. Times are from the machine that made the baseline, so run `--update` on the old code first if yours is slower.

What the compilers say is stored in `benchmark/compiler`. To add a project, list it in `benchmark/projects.yml`, make a SCIP index of the same commit, and run `bin/benchmark --compiler index.scip NAME`.

## Optional: a compiler's index

Any `*.scip` file at the root, or up to two folders down, is read as well, and settles calls that types in the code don't reveal. Make one with [scip-typescript, scip-python, scip-go, rust-analyzer and others](https://github.com/scip-code/scip#tools-using-scip). Uses on lines that have changed since are ignored.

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

### Leaving files out

Everything git tracks, or would track, is read, except minified files and dependency folders such as `node_modules` and `vendor`. To leave out more, list paths or globs in a `.codegraphignore` at the root, one per line:

```
# static copies
public/tinymce
script/oneoffs/20{22,23}/**
```

In a Rails app, files the app never loads (`script`, `db`, and anything else outside `app`, `lib`, `config`, `spec`, `test`, `exe` and `bin`) link to the code they use, but what they define or patch is kept to that file: a script's version of `Order#pay` is `rb:Order@script/fix.rb#pay`.

## Tools

| tool                | answers                                                                                                                                                                                                                                                                       |
| ------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `search`            | find nodes by name/id fragment, optional `kind`                                                                                                                                                                                                                               |
| `describe`          | locations, props, ancestors (MRO), edge counts                                                                                                                                                                                                                                |
| `references`        | who uses X (callers, routes, renders, importers…) with confidence; works on whole files and Vuex modules; `include_name_only` adds untyped same-name call sites                                                                                                               |
| `outgoing`          | what X uses                                                                                                                                                                                                                                                                   |
| `hierarchy`         | ancestors / descendants / includers of a class, overrides of a method, what contains anything else and what it contains                                                                                                                                                       |
| `members`           | methods incl. Rails-generated ones (associations, columns, scopes, enums, delegates), table columns, Vuex entries, definitions in a file; `inherited`                                                                                                                         |
| `traverse`          | BFS along chosen edge types, in or out                                                                                                                                                                                                                                        |
| `path`              | shortest path between two nodes                                                                                                                                                                                                                                               |
| `impact`            | transitive dependents grouped by kind (specs, routes, views, components…)                                                                                                                                                                                                     |
| `unused`            | dead-code candidates of any kind (methods, components, columns, tables, files, i18n keys…), unreferenced vs name-matched only vs spec-only vs script-only vs callable by an outside parent class; `kind: "route"` lists routes to missing actions and routes nothing links to |
| `outline`           | definitions in a file                                                                                                                                                                                                                                                         |
| `stats` / `reindex` |                                                                                                                                                                                                                                                                               |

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
| `class`, `interface`, `enum`, `method`, `function`, `field`, `constant`    | `py:shop.orders.Order#pay`, `go:cmd.App#Run`, `cs:Shop.Order`       | other languages: `py go java kt scala cs php rs swift dart ex lua c cpp`                             |
| `external`                                                                 | `rb:ActiveRecord::Base`, `rb:ActiveRecord::Base.where`              | referenced but not defined in the repo                                                               |
| `table`, `column`                                                          | `db:proposals`, `db:proposals.title`                                | from `db/schema.rb`, or from model classes in other frameworks                                       |
| `route`                                                                    | `route:GET /trips/:id(.:format)`                                    | `props.helper`, `props.controller`, `props.action`; `PAGE` for routes in the browser                 |
| `view`                                                                     | `view:app/views/trips/show.html.erb`                                | ERB, Django, Jinja, Blade, Twig, Razor and similar templates                                         |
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
