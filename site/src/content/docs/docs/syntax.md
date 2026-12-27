---
title: Jakefile Syntax
description: Learn the Jakefile syntax and structure.
---

## Comments

```jake
# This is a comment
task foo:  # Inline comment
    echo "Hello"
```

### Doc Comments

Comments placed **immediately before** a recipe (no blank lines) are captured as documentation and shown in `jake -l`:

```jake
# Build the application binary
task build:
    zig build
```

A blank line between the comment and recipe **prevents** capture, making it easy to use section headers:

```jake
# ============================================
# Build Section
# ============================================

task build:  # This has no doc comment
    zig build
```

For recipe descriptions, use `@desc` on the line immediately before the recipe definition:

```jake
@desc "Build the application"
task build:
    zig build
```

## Indentation

Commands must be indented with **4 spaces** or **1 tab**:

```jake
task example:
    echo "Line 1"
    echo "Line 2"
```

## Line Continuation

Long commands can span multiple lines. End a line with a trailing `\` (the
backslash must be the final character before the line ending) and the next
indented line joins it into a single shell invocation:

```jake
task long-command:
    echo "This is a very long command" \
         "that spans multiple lines"
```

Rules:

- The backslash must be the last character of the physical line. A backslash
  followed by spaces does not continue.
- The continued line must be indented as part of the recipe body. Jake removes
  the continuation backslash, the line ending, and the next line's indentation.
- Jake inserts no separator. Keep a space before the backslash if the joined
  text needs one.
- Shell variables and command chains stay in the same shell process across
  continued lines.
- An even run of trailing backslashes (e.g. `\\`) is literal and does not
  continue the line.
- Metadata and hook directives (`@cd`, `@shell`, `@pre`, `@post`, `@on_error`)
  remain single-line.

## Variables

### Defining Variables

```jake
name = "Jake"
version = "1.0.0"
```

### Using Variables

Use `{{variable}}` syntax in commands:

```jake
greeting = "Hello"
target = "World"

task greet:
    echo "{{greeting}}, {{target}}!"
```

Output: `Hello, World!`

### Variable Scope

Variables are global and available to all recipes:

```jake
project = "myapp"

task build:
    echo "Building {{project}}"

task test:
    echo "Testing {{project}}"
```

## Recipe Types

Jake supports three types of recipes:

| Type   | Keyword | Runs When                              | Best For                        |
| ------ | ------- | -------------------------------------- | ------------------------------- |
| Task   | `task`  | Always                                 | Commands, scripts, development  |
| File   | `file`  | Output missing or dependencies changed | Build artifacts, compilation    |
| Simple | (none)  | Always                                 | Quick recipes, Make-like syntax |

### Task Recipes

Always run when invoked:

```jake
task clean:
    rm -rf dist/

task dev:
    npm run dev
```

### File Recipes

Only run if output is missing or dependencies changed:

```jake
file dist/app.js: src/**/*.ts
    esbuild src/index.ts --bundle --outfile=dist/app.js
```

File recipes are build artifacts, not user-facing commands, so they are hidden
from `jake --list` / `-l` by default. Show them with `jake --list --all` (listed
under `(hidden)`) or `jake --type file`. They still run by name (`jake dist/app.js`)
and work as dependencies of other recipes.

### Simple Recipes

No keyword, Make-like syntax (also supports parameters and dependencies):

```jake
build target="debug":
    cargo build --profile {{target}}

test: [build]
    cargo test
```

## Recipe Aliases

Define alternative names:

```jake
@alias b compile
task build:
    cargo build
```

Now `jake build`, `jake b`, and `jake compile` all work.

## Private Recipes

Hide recipes from `jake --list` using either method:

### Underscore Prefix

Prefix the recipe name with `_`:

```jake
task _internal-helper:
    echo "Hidden from jake --list"

task public-task: [_internal-helper]
    echo "Uses the private helper"
```

### @hidden Directive

Use the `@hidden` directive before the recipe:

```jake
@hidden
task internal-helper:
    echo "Hidden from jake --list"

task public-task: [internal-helper]
    echo "Uses the private helper"
```

Both methods hide the recipe from normal listings. Use `jake --all` or `jake -a` to see all recipes including hidden ones.
