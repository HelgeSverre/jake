---
title: Migrating from Taskfile
description: Convert your Taskfile.yml to a Jakefile.
tableOfContents:
  minHeadingLevel: 2
  maxHeadingLevel: 2
---

Taskfile (taskfile.dev) is a YAML-based task runner. Jake covers the same ground with a lighter, Make-inspired syntax — no YAML indentation or `version:` boilerplate.

## Syntax Comparison

| Taskfile                | Jake                   |
| ----------------------- | ---------------------- |
| `version: '3'`          | Not needed             |
| `tasks:` block          | Top-level recipes      |
| `desc:`                 | `@desc` or doc comment |
| `cmds:` array           | Indented commands      |
| `deps:`                 | `[dependencies]`       |
| `vars:`                 | Variable assignments   |
| `dotenv:`               | `@dotenv`              |
| `sources:`/`generates:` | File recipe            |
| `includes:`             | `@import`              |
| `preconditions:`        | `@needs`, `@require`   |
| `prompt:`               | `@confirm`             |

## Basic Task Conversion

### Taskfile

```yaml
version: "3"

tasks:
  build:
    desc: Build the application
    cmds:
      - go build -o app
      - echo "Done"
```

### Jake

```jake
# Build the application
task build:
    go build -o app
    echo "Done"
```

## Variables

### Taskfile

```yaml
version: "3"

vars:
  APP_NAME: myapp
  VERSION:
    sh: git describe --tags

tasks:
  show:
    cmds:
      - echo "{{.APP_NAME}} v{{.VERSION}}"
```

### Jake

Jake variables hold static strings rather than shell-evaluated expressions. Use shell substitution inside the command when you need dynamic output:

```jake
app_name = "myapp"

task show:
    echo "{{app_name}} v$(git describe --tags)"
```

## Dependencies

### Taskfile

```yaml
tasks:
  build:
    deps: [clean, install]
    cmds:
      - go build -o app

  clean:
    cmds:
      - rm -rf dist/

  install:
    cmds:
      - go mod download
```

### Jake

```jake
task build: [clean, install]
    go build -o app

task clean:
    rm -rf dist/

task install:
    go mod download
```

## File Tracking (sources/generates)

### Taskfile

```yaml
tasks:
  bundle:
    desc: Bundle JavaScript files
    sources:
      - src/**/*.js
      - package.json
    generates:
      - dist/bundle.js
    cmds:
      - esbuild src/index.js --bundle --outfile=dist/bundle.js
```

### Jake

```jake
# Bundle JavaScript files
file dist/bundle.js: src/**/*.js package.json
    esbuild src/index.js --bundle --outfile=dist/bundle.js
```

Jake tracks file dependencies with SHA-256 content hashes, just like Taskfile's checksum method, so changes are caught even when modification timestamps match.

## Environment Variables

### Taskfile

```yaml
version: "3"

dotenv: [".env", ".env.local"]

env:
  DEBUG: true

tasks:
  serve:
    env:
      PORT: 8080
    cmds:
      - ./server
```

### Jake

```jake
@dotenv
@dotenv ".env.local"
@export DEBUG=true

task serve:
    PORT=8080 ./server
```

## Includes / Imports

### Taskfile

```yaml
version: "3"

includes:
  docker:
    taskfile: ./tasks/Docker.yml
    dir: ./docker
    vars:
      IMAGE: myapp

tasks:
  build:
    cmds:
      - task: docker:build
```

### Jake

```jake
@import "tasks/docker.jake" as docker rooted

task build: [docker.build]
    echo "Build complete"
```

The trailing `rooted` modifier (or a `@rooted` directive inside `tasks/docker.jake`) runs the imported module's recipes relative to its own directory, matching Taskfile's `dir:` option.

## Preconditions

### Taskfile

```yaml
tasks:
  deploy:
    preconditions:
      - sh: test -f .env
        msg: ".env file required"
      - sh: command -v kubectl
        msg: "kubectl not installed"
    cmds:
      - kubectl apply -f deploy.yaml
```

### Jake

```jake
@needs kubectl
task deploy:
    @if !exists(.env)
        echo ".env file required"
        exit 1
    @end
    kubectl apply -f deploy.yaml
```

Or more concisely with `@require` for environment checks (stacked directly above the recipe so it only runs for `deploy`; leave a blank line after `@require` to check globally):

```jake
@require KUBECONFIG
@needs kubectl
task deploy:
    kubectl apply -f deploy.yaml
```

## Confirmation Prompts

### Taskfile

```yaml
tasks:
  deploy:
    prompt: Deploy to production?
    cmds:
      - ./deploy.sh
```

### Jake

```jake
task deploy:
    @confirm "Deploy to production?"
    ./deploy.sh
```

## For Loops

### Taskfile

```yaml
tasks:
  build-images:
    vars:
      IMAGES: nginx postgres redis
    cmds:
      - for: { var: IMAGES, split: " " }
        cmd: docker build -t {{.ITEM}} .
```

### Jake

```jake
task build-images:
    @each nginx postgres redis
        docker build -t {{item}} .
    @end
```

## Deferred Commands (Cleanup)

### Taskfile

```yaml
tasks:
  test:
    cmds:
      - docker-compose up -d
      - defer: docker-compose down
      - go test ./...
```

### Jake

```jake
task test:
    @pre docker-compose up -d
    go test ./...
    @post docker-compose down
```

Post-hooks run even if the recipe fails.

## Platform-Specific Tasks

### Taskfile

```yaml
tasks:
  install:
    platforms: [linux, darwin]
    cmds:
      - make install

  install-windows:
    platforms: [windows]
    cmds:
      - choco install myapp
```

### Jake

```jake
@platform linux macos
task install:
    make install

@platform windows
task install:
    choco install myapp
```

## Complete Migration Example

### Before (Taskfile.yml)

```yaml
version: "3"

dotenv: [".env"]

vars:
  APP_NAME: myapp
  BUILD_DIR: dist

tasks:
  default:
    deps: [build]

  build:
    desc: Build the application
    deps: [clean, install]
    sources:
      - src/**/*.go
      - go.mod
    generates:
      - "{{.BUILD_DIR}}/{{.APP_NAME}}"
    cmds:
      - mkdir -p {{.BUILD_DIR}}
      - go build -o {{.BUILD_DIR}}/{{.APP_NAME}}

  install:
    desc: Install dependencies
    cmds:
      - go mod download
    sources:
      - go.mod
      - go.sum

  clean:
    desc: Remove build artifacts
    cmds:
      - rm -rf {{.BUILD_DIR}}

  test:
    desc: Run tests
    deps: [build]
    cmds:
      - go test ./... -v

  deploy:
    desc: Deploy to server
    deps: [test]
    prompt: "Deploy to production?"
    cmds:
      - rsync -avz {{.BUILD_DIR}}/ server:/app/
```

### After (Jakefile)

```jake
@dotenv

app_name = "myapp"
build_dir = "dist"

@default
@desc "Build the application"
task build: [clean, install, dist/myapp]

# Note: file recipe targets are literal — variable interpolation isn't allowed
# in the target name itself. Use the literal output path here, and reference
# {{app_name}} only in the body.
file dist/myapp: src/**/*.go go.mod
    mkdir -p {{build_dir}}
    go build -o {{build_dir}}/{{app_name}}

@desc "Install dependencies"
task install:
    @cache go.mod go.sum
    go mod download

@desc "Remove build artifacts"
task clean:
    rm -rf {{build_dir}}

@desc "Run tests"
task test: [build]
    go test ./... -v

@desc "Deploy to server"
task deploy: [test]
    @confirm "Deploy to production?"
    rsync -avz {{build_dir}}/ server:/app/
```

## CLI Comparison

| Taskfile                | Jake                                        |
| ----------------------- | ------------------------------------------- |
| `task`                  | `jake`                                      |
| `task build`            | `jake build`                                |
| `task --list`           | `jake --list`                               |
| `task --dry`            | `jake -n`                                   |
| `task --watch`          | `jake -w`                                   |
| `task --parallel t1 t2` | `jake -j all` (with `task all: [t1, t2]`)   |
| `task --force`          | `rm -rf .jake && jake build`                |
| `task build VAR=value`  | `jake build var=value` (or `VAR=value jake build`) |

## Key Differences

1. **Syntax** — Jake uses a Makefile-inspired DSL instead of YAML, with no `version:` header or deep nesting
2. **File recipes** — Dedicated `file` targets replace `sources:` / `generates:` blocks
3. **Parallelism** — Jake runs one target recipe and parallelizes its dependency graph with `-j`
4. **Footprint** — Single native Zig binary with sub-2ms startup

## What You Keep

- Checksum-based file tracking
- Parallel execution
- Includes with namespacing
- Environment variable support
- Watch mode
- Cross-platform support

## See Also

- [Migrating from Make](/guides/migrating-from-make/) - For Make users
- [File Targets](/docs/file-targets/) - Jake's file recipes
- [Imports](/docs/imports/) - Organizing with imports
