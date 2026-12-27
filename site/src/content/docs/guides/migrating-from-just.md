---
title: Migrating from Just
description: A guide to converting your justfile to a Jakefile.
tableOfContents:
  minHeadingLevel: 2
  maxHeadingLevel: 2
---

If you're coming from Just, the transition to Jake is smooth. Most syntax is similar or identical.

## Syntax Comparison

| Just                  | Jake                                              |
| --------------------- | ------------------------------------------------- |
| `recipe:`             | `task recipe:` (or simple `recipe:` syntax)       |
| `{{var}}`             | `{{var}}` (same!)                                 |
| `recipe arg:`         | `task recipe arg:` (defaultless params required)  |
| `set dotenv-load`     | `@dotenv`                                         |
| `@recipe` (quiet)     | `@quiet` (hide echo) or `@silent` (hide status)   |
| `[group('x')]`        | `@group x`                                        |
| `[confirm]`           | `@confirm "message"`                              |
| `[private]`           | `@hidden` or prefix with `_`                      |

## Key Differences

### Recipe Keyword

Just uses bare recipe names. Jake prefers the `task` keyword for clarity, but also supports simple syntax (including parameters):

```jake
# Jake with task keyword (recommended)
task build target="release":
    cargo build --profile {{target}}

# Jake with simple syntax (Just-like)
build target="release":
    cargo build --profile {{target}}
```

### .env Loading

Just uses a global setting. Jake uses a directive:

```jake
# Just: set dotenv-load
# Jake:
@dotenv
@dotenv ".env.local"  # Can load multiple files
```

### Groups

Just uses attributes. Jake uses a directive:

```jake
# Just: [group: 'build']
# Jake:
@group build
task compile:
    cargo build
```

### Confirmations

Just uses an attribute. Jake uses a directive with a message:

```jake
# Just: [confirm]
# Jake:
task deploy:
    @confirm "Deploy to production?"
    ./deploy.sh
```

### Private Recipes

Just uses an attribute. Jake supports both `@hidden` directive and underscore prefix:

```jake
# Just: [private]
# Jake option 1: @hidden directive
@hidden
task helper:
    echo "I'm hidden from --list"

# Jake option 2: underscore prefix
task _other-helper:
    echo "Also hidden from --list"

task public: [helper, _other-helper]
    echo "I use the hidden helpers"
```

## Example Migration

### Before (justfile)

```just
set dotenv-load

default:
    @just --list

build:
    cargo build

test: build
    cargo test

[confirm("Deploy to production?")]
[group: 'deploy']
deploy: test
    ./deploy.sh
```

### After (Jakefile)

```jake
@dotenv

@default
@silent
task list:
    jake --list

task build:
    cargo build

task test: [build]
    cargo test

@group deploy
task deploy: [test]
    @confirm "Deploy to production?"
    ./deploy.sh
```

## What Jake Adds

Migrating from Just gives you new capabilities:

### 1. File-Based Dependencies

Track source files with SHA-256 content hashes and only rebuild when inputs change:

```jake
file dist/bundle.js: src/**/*.ts
    esbuild src/index.ts --bundle --outfile=dist/bundle.js
```

This skips the build if no TypeScript files changed since the last run.

### 2. Glob Patterns

Reference files with wildcards:

```jake
file dist/app.js: src/**/*.ts
    tsc --outFile dist/app.js
```

### 3. Parallel Execution

Run independent tasks simultaneously:

```bash
jake -j4 all    # 4 parallel workers
jake -j all     # Use CPU count
```

### 4. Pre/Post Hooks

Run setup and cleanup around recipes:

```jake
task deploy:
    @pre echo "Starting deployment..."
    ./deploy.sh
    @post echo "Deployment complete!"
```

### 5. Watch Mode

Re-run tasks when files change:

```bash
jake -w build
jake -w "src/**/*.ts" build
```

### 6. @needs Directive

Verify tools exist before running:

```jake
task build:
    @needs node npm esbuild
    npm run build
```

### 7. Error Hooks

Handle failures globally, for a specific recipe, or inside a recipe body:

```jake
@on_error notify "Build failed!"
@on_error deploy: ./rollback.sh

task build:
    npm run build
```

## Migration Tips

1. **Add `task` keyword** — Makes intent clear alongside `file` targets (or keep simple syntax)
2. **Convert attributes** — Replace `[...]` with `@...` directives
3. **Move dotenv** — Change `set dotenv-load` to `@dotenv`
4. **Use file recipes** — Replace always-run tasks with `file` targets where incremental builds help
5. **Add parallelism** — Run independent dependencies concurrently with `-j`

## Gradual Migration

Jake automatically detects an existing `justfile` alongside your `Jakefile` and exposes its recipes under a `just.` prefix:

```bash
jake --external just   # List discovered justfile recipes
jake just.test         # Delegate to just while migrating
```

Move recipes over at your own pace, verify behavior side by side, and delete the `justfile` once you're done.

## See Also

- [External Build Systems](/docs/external-build-systems/) — Run Just recipes alongside Jake
- [File Targets](/docs/file-targets/) — Learn about file-based caching
- [Watch Mode](/docs/watch-mode/) — Automatic rebuilds
- [Directives Reference](/reference/directives/) — All Jake directives
