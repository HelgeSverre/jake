---
title: Migrating from Make
description: A guide to converting your Makefile to a Jakefile.
tableOfContents:
  minHeadingLevel: 2
  maxHeadingLevel: 2
---

If you're coming from GNU Make, this guide maps common Makefile patterns to their Jake equivalents.

## Syntax Changes

| Make               | Jake                       |
| ------------------ | -------------------------- |
| `target: deps`     | `task target: [deps]`      |
| `$(VAR)`           | `{{VAR}}`                  |
| `.PHONY: target`   | `task target:` (automatic) |
| Tab required       | 4 spaces or tab            |
| `$@` (target name) | Explicit path/name         |
| `$<` (first dep)   | Explicit path/name         |
| `%.o: %.c`         | Explicit `file` recipes    |

## Key Differences

### No Tab Sensitivity

Make requires literal tabs for recipe indentation. Jake accepts either spaces or tabs:

```jake
task build:
    echo "Hello"  # 4 spaces or a tab
```

### No .PHONY Required

In Make, you must declare `.PHONY` for non-file targets so a file with the same name doesn't shadow them. In Jake, `task` recipes always run, while `file` recipes track output files using SHA-256 content hashes (rebuilding whenever an input changes, even if modification timestamps match):

```jake
# Always runs — no .PHONY declaration needed
task clean:
    rm -rf dist/
```

`file` recipes are hidden from default `jake --list` output to keep task lists clean; pass `jake --list --all` or `jake --type file` to inspect them.

### Clear Variable Syntax

Make uses `$(VAR)`, `${VAR}`, `$@`, and `$<` — which collide visually with shell variables. Jake keeps them separate: `{{var}}` expands Jake variables, while `$VAR` passes straight through to your shell:

```jake
cc = "gcc"
cflags = "-Wall"

task build:
    {{cc}} {{cflags}} -c main.c
```

### Dependencies in Brackets

Make lists dependencies after the colon. Jake uses `[brackets]` for task dependencies:

```jake
# Make: test: build
# Jake:
task test: [build]
    cargo test
```

## Example Migration

### Before (Makefile)

```make
CC = gcc
CFLAGS = -Wall -O2

.PHONY: all clean test

all: build test

build: main.o utils.o
	$(CC) -o app main.o utils.o

%.o: %.c
	$(CC) $(CFLAGS) -c $<

test: build
	./test_runner

clean:
	rm -f *.o app
```

### After (Jakefile)

```jake
cc = "gcc"
cflags = "-Wall -O2"

@default
task all: [app, test]
    echo "Done"

file app: main.o utils.o
    {{cc}} -o app main.o utils.o

file main.o: main.c
    {{cc}} {{cflags}} -c main.c -o main.o

file utils.o: utils.c
    {{cc}} {{cflags}} -c utils.c -o utils.o

task test: [app]
    ./test_runner

task clean:
    rm -f *.o app
```

## What You Gain

Migrating from Make to Jake gives you:

1. **Readable syntax** — No more deciphering `$@`, `$<`, or tab errors
2. **Content-hashed file targets** — SHA-256 change detection instead of timestamp-only checks
3. **Glob patterns** — Use `src/**/*.ts` instead of `$(wildcard ...)`
4. **Parameters** — Pass named or positional arguments to recipes with optional defaults
5. **Conditionals** — `@if`/`@elif`/`@else` with `!`, `&&`, and `||` instead of shell gymnastics
6. **Imports** — Organize large projects with namespaced, optionally `@rooted` modules
7. **Built-in watch mode** — Re-run on changes with `jake -w`

## Gradual Migration

You don't have to convert your entire `Makefile` at once. Jake automatically discovers a `Makefile` alongside your `Jakefile` and exposes its targets under a `make.` prefix:

```bash
jake --external make   # List discovered Makefile targets
jake make.build        # Run a legacy Makefile target through Jake
```

Move targets into your `Jakefile` one at a time, and delete the `Makefile` when nothing is left.

## Migration Tips

1. **Start with tasks** — Convert your `.PHONY` targets to `task` recipes first
2. **Convert file rules** — Replace pattern rules with `file` recipes and glob dependencies
3. **Separate variables** — Use `{{var}}` for Jakefile variables and `$VAR` for shell/environment variables
4. **Remove workarounds** — Drop shell boilerplate for `.env` loading (`@dotenv`), tool checks (`@needs`), and prompts (`@confirm`)

## See Also

- [External Build Systems](/docs/external-build-systems/) — Run Make targets alongside Jake
- [File Targets](/docs/file-targets/) — Learn about `file` recipes
- [Dependencies](/docs/dependencies/) — Dependency syntax details
- [Variables](/docs/variables/) — Variable expansion
