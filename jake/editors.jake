# Editor extension build tasks

# ============================================================================
# VS Code Extension
# ============================================================================

@group editors
@desc "Package VS Code extension as .vsix"
task vscode-package:
    @needs npm
    @cd editors/vscode-jake
        npm install --silent
        npx @vscode/vsce package --no-dependencies
    echo "Package created: editors/vscode-jake/*.vsix"

@group editors
@desc "Install VS Code extension locally"
task vscode-install: [vscode-package]
    @needs code "VS Code CLI (install from VS Code command palette)"
    code --install-extension editors/vscode-jake/*.vsix
    echo "Extension installed! Reload VS Code to activate."

@group editors
@desc "Publish VS Code extension to marketplace"
task vscode-publish:
    @needs npm
    @confirm Publish to VS Code Marketplace? (requires VSCE_PAT env var)
    @require VSCE_PAT
    @cd editors/vscode-jake
        npx @vscode/vsce publish
    echo "Extension published!"

@group editors
@desc "Validate VS Code extension package.json"
task vscode-validate:
    @needs node
    @cd editors/vscode-jake
        node -e "const p = require('./package.json'); console.log('Name:', p.name); console.log('Version:', p.version); console.log('Languages:', p.contributes.languages.length); console.log('Grammars:', p.contributes.grammars.length);"

@group editors
@desc "Clean VS Code extension build artifacts"
task vscode-clean:
    @ignore
    rm -rf editors/vscode-jake/node_modules editors/vscode-jake/*.vsix
    echo "VS Code extension cleaned"

@group editors
@desc "Launch VS Code with extension loaded from source (fast dev mode)"
task vscode-run:
    @needs code "VS Code CLI (install from VS Code command palette)"
    code --extensionDevelopmentPath=editors/vscode-jake
    echo "Launched VS Code Extension Development Host"
    echo "Open a Jakefile to test syntax highlighting"

@group editors
@desc "Package, install, and validate extension"
task vscode-dev: [vscode-package, vscode-install, vscode-validate]
    echo ""
    echo "VS Code extension installed and validated!"
    echo ""
    echo "Tips:"
    echo "  - Run 'jake editors.vscode-run' for fast testing from source"
    echo "  - Run 'jake editors.vscode-dev -w' to auto-rebuild on changes"

# ============================================================================
# Tree-sitter Grammar (for Zed, Neovim, Helix)
# ============================================================================

@group editors
@desc "Generate tree-sitter parser (requires grammar.js)"
task tree-sitter-generate:
    @needs npx
    @if exists(editors/tree-sitter-jake/grammar.js)
        @cd editors/tree-sitter-jake
            npx tree-sitter generate
        echo "Parser generated: editors/tree-sitter-jake/src/parser.c"
    @else
        echo "Tree-sitter grammar not yet created."
        echo "Create editors/tree-sitter-jake/grammar.js first."
    @end

@group editors
@desc "Test tree-sitter grammar"
task tree-sitter-test:
    @needs npx
    @if exists(editors/tree-sitter-jake/grammar.js)
        @cd editors/tree-sitter-jake
            npx tree-sitter test
    @else
        echo "Tree-sitter grammar not yet created."
    @end

@group editors
@desc "Parse a file with tree-sitter (for debugging)"
task tree-sitter-parse:
    @needs npx
    @if exists(editors/tree-sitter-jake/grammar.js)
        @cd editors/tree-sitter-jake
            npx tree-sitter parse ../../Jakefile
    @else
        echo "Tree-sitter grammar not yet created."
    @end

# ============================================================================
# Vim/Neovim
# ============================================================================

@group editors
@desc "Install Vim syntax files to ~/.vim"
@platform macos linux
task vim-install:
    @if exists(editors/vim-jake/syntax/jake.vim)
        mkdir -p ~/.vim/syntax ~/.vim/ftdetect ~/.vim/ftplugin
        cp editors/vim-jake/syntax/jake.vim ~/.vim/syntax/
        cp editors/vim-jake/ftdetect/jake.vim ~/.vim/ftdetect/
        cp editors/vim-jake/ftplugin/jake.vim ~/.vim/ftplugin/
        echo "Vim syntax files installed to ~/.vim"
    @else
        echo "Vim plugin not yet created at editors/vim-jake/"
    @end

@group editors
@desc "Install Neovim syntax files to ~/.config/nvim"
@platform macos linux
task neovim-install:
    @if exists(editors/vim-jake/syntax/jake.vim)
        mkdir -p ~/.config/nvim/syntax ~/.config/nvim/ftdetect ~/.config/nvim/ftplugin
        cp editors/vim-jake/syntax/jake.vim ~/.config/nvim/syntax/
        cp editors/vim-jake/ftdetect/jake.vim ~/.config/nvim/ftdetect/
        cp editors/vim-jake/ftplugin/jake.vim ~/.config/nvim/ftplugin/
        echo "Neovim syntax files installed to ~/.config/nvim"
    @else
        echo "Vim plugin not yet created at editors/vim-jake/"
    @end

@group editors
@desc "Launch Neovim with plugin loaded from source (fast dev mode)"
@platform macos linux
task neovim-run:
    @needs nvim
    nvim --cmd "set rtp+=editors/vim-jake" --cmd "syntax on" --cmd "filetype plugin on" Jakefile

@group editors
@desc "Launch Vim with plugin loaded from source (fast dev mode)"
@platform macos linux
task vim-run:
    @needs vim
    vim --cmd "set rtp+=editors/vim-jake" --cmd "syntax on" --cmd "filetype plugin on" Jakefile

# ============================================================================
# IntelliJ IDEA / JetBrains
# ============================================================================

@group editors
@desc "Build IntelliJ plugin"
task intellij-build:
    @if exists(editors/intellij-jake/build.gradle.kts)
        @cd editors/intellij-jake
            ./gradlew buildPlugin
        echo "Plugin built: editors/intellij-jake/build/distributions/"
    @else
        echo "IntelliJ plugin not yet created at editors/intellij-jake/"
    @end

@group editors
@desc "Clean IntelliJ plugin build artifacts"
task intellij-clean:
    @ignore
    rm -rf editors/intellij-jake/build editors/intellij-jake/.gradle
    echo "IntelliJ plugin cleaned"

@group editors
@desc "Build and launch JetBrains IDE (ide=idea|goland|phpstorm|pycharm|rustrover|webstorm|all)"
task intellij-dev ide="idea": [intellij-build]
    @if eq({{ide}}, "all")
        echo "Launching all JetBrains IDEs..."
        @cd editors/intellij-jake
            ./gradlew runIde &
            ./gradlew runIde -PalternativeIdePath="/Applications/GoLand.app" &
            ./gradlew runIde -PalternativeIdePath="/Applications/PhpStorm.app" &
            ./gradlew runIde -PalternativeIdePath="/Applications/PyCharm.app" &
            ./gradlew runIde -PalternativeIdePath="/Applications/RustRover.app" &
            ./gradlew runIde -PalternativeIdePath="/Applications/WebStorm.app" &
            wait
    @elif eq({{ide}}, "idea")
        @cd editors/intellij-jake
            ./gradlew runIde
    @elif eq({{ide}}, "goland")
        @cd editors/intellij-jake
            ./gradlew runIde -PalternativeIdePath="/Applications/GoLand.app"
    @elif eq({{ide}}, "phpstorm")
        @cd editors/intellij-jake
            ./gradlew runIde -PalternativeIdePath="/Applications/PhpStorm.app"
    @elif eq({{ide}}, "pycharm")
        @cd editors/intellij-jake
            ./gradlew runIde -PalternativeIdePath="/Applications/PyCharm.app"
    @elif eq({{ide}}, "rustrover")
        @cd editors/intellij-jake
            ./gradlew runIde -PalternativeIdePath="/Applications/RustRover.app"
    @elif eq({{ide}}, "webstorm")
        @cd editors/intellij-jake
            ./gradlew runIde -PalternativeIdePath="/Applications/WebStorm.app"
    @else
        echo "Unknown IDE: {{ide}}"
        echo "Valid options: idea, goland, phpstorm, pycharm, rustrover, webstorm, all"
    @end

@group editors
@desc "Publish IntelliJ plugin to JetBrains Marketplace"
task intellij-publish:
    @confirm Publish to JetBrains Marketplace? (requires PUBLISH_TOKEN env var)
    @require PUBLISH_TOKEN
    @cd editors/intellij-jake
        ./gradlew publishPlugin
    echo "Plugin published!"

# ============================================================================
# Sublime Text
# ============================================================================

@group editors
@desc "Install Sublime Text syntax files"
@platform macos linux
task sublime-install:
    @if exists(editors/sublime-jake/Jake.tmLanguage.json)
        @if is_macos()
            mkdir -p ~/Library/Application\ Support/Sublime\ Text/Packages/Jake
            cp editors/sublime-jake/Jake.tmLanguage.json ~/Library/Application\ Support/Sublime\ Text/Packages/Jake/
            cp editors/sublime-jake/Comments.tmPreferences ~/Library/Application\ Support/Sublime\ Text/Packages/Jake/
            cp editors/sublime-jake/Jake.sublime-settings ~/Library/Application\ Support/Sublime\ Text/Packages/Jake/
            echo "Sublime Text syntax installed to ~/Library/Application Support/Sublime Text/Packages/Jake/"
        @elif is_linux()
            mkdir -p ~/.config/sublime-text/Packages/Jake
            cp editors/sublime-jake/Jake.tmLanguage.json ~/.config/sublime-text/Packages/Jake/
            cp editors/sublime-jake/Comments.tmPreferences ~/.config/sublime-text/Packages/Jake/
            cp editors/sublime-jake/Jake.sublime-settings ~/.config/sublime-text/Packages/Jake/
            echo "Sublime Text syntax installed to ~/.config/sublime-text/Packages/Jake/"
        @end
    @else
        echo "Sublime plugin not yet created at editors/sublime-jake/"
    @end

@group editors
@desc "Install Sublime Text syntax and open current directory"
@platform macos linux
task sublime-run: [sublime-install]
    @needs subl "Sublime Text CLI (install from Sublime Text: Tools > Install subl)"
    subl .
    echo "Opened current directory in Sublime Text"
    echo "Open a Jakefile or .jake file to test syntax highlighting"

@group editors
@desc "Uninstall Sublime Text syntax files"
@platform macos linux
task sublime-uninstall:
    @if is_macos()
        @ignore
        rm -rf ~/Library/Application\ Support/Sublime\ Text/Packages/Jake
        echo "Sublime Text syntax uninstalled"
    @elif is_linux()
        @ignore
        rm -rf ~/.config/sublime-text/Packages/Jake
        echo "Sublime Text syntax uninstalled"
    @end

# ============================================================================
# Helix (macOS/Linux only - Helix config uses ~/.config)
# ============================================================================

@group editors
@desc "Build and install tree-sitter grammar for Helix"
@platform macos linux
task helix-install:
    @needs npx hx
    @cd editors/tree-sitter-jake
        npx tree-sitter generate
        npx tree-sitter build -o ~/.config/helix/runtime/grammars/jake.so
    mkdir -p ~/.config/helix/runtime/queries/jake
    cp editors/tree-sitter-jake/queries-src/*.scm ~/.config/helix/runtime/queries/jake/
    @if exists(~/.config/helix/languages.toml)
        echo "Note: ~/.config/helix/languages.toml already exists"
        echo "Add the following if Jake is not configured:"
    @else
        printf '%s\n' '[[language]]' 'name = "jake"' 'scope = "source.jake"' 'injection-regex = "jake"' 'file-types = ["jake", { glob = "Jakefile" }, { glob = "*.jake" }]' 'roots = ["Jakefile"]' 'comment-token = "#"' 'indent = { tab-width = 4, unit = "    " }' 'grammar = "jake"' '' '[[grammar]]' 'name = "jake"' 'source = { path = "{{absolute_path("editors/tree-sitter-jake")}}" }' > ~/.config/helix/languages.toml
    @end
    echo "Helix grammar installed. Check with: hx --health jake"

@group editors
@desc "Open current directory in Helix to test Jake highlighting"
@platform macos linux
task helix-run:
    @needs hx
    hx Jakefile

@group editors
@desc "Show Helix Jake language health status"
@platform macos linux
task helix-health:
    @needs hx
    hx --health jake

@group editors
@desc "Uninstall Helix Jake grammar"
@platform macos linux
task helix-uninstall:
    @ignore
    rm -f ~/.config/helix/runtime/grammars/jake.so
    rm -rf ~/.config/helix/runtime/queries/jake
    echo "Helix Jake grammar uninstalled"
    echo "Note: You may want to remove the Jake section from ~/.config/helix/languages.toml"

# ============================================================================
# Zed
# ============================================================================

@group editors
@desc "Build Zed extension (WASM compilation)"
task zed-build:
    @needs cargo
    @cd editors/zed-jake
        cargo build --target wasm32-wasip1 --release
    echo "Zed extension built"
    echo ""
    echo "To install: In Zed, go to Extensions → Install Dev Extension"
    echo "            Select: editors/zed-jake"

@group editors
@desc "Clean Zed extension build artifacts"
task zed-clean:
    @ignore
    rm -rf editors/zed-jake/target editors/zed-jake/grammars
    echo "Zed extension cleaned"

# ============================================================================
# All Editors
# ============================================================================

@group editors
@desc "Build all editor extensions"
task all: [vscode-package, intellij-build]
    echo "All editor extensions built!"
    @if exists(editors/tree-sitter-jake/grammar.js)
        echo "  - Tree-sitter: run 'jake editors.tree-sitter-generate'"
    @end

@group editors
@desc "Show status of all editor extensions"
task status:
    echo "Editor Extension Status:"
    echo ""
    @if exists(editors/vscode-jake/package.json)
        echo "  VS Code:      OK (editors/vscode-jake/)"
    @else
        echo "  VS Code:      NOT CREATED"
    @end
    @if exists(editors/intellij-jake/build.gradle.kts)
        echo "  IntelliJ:     OK (editors/intellij-jake/)"
    @else
        echo "  IntelliJ:     NOT CREATED"
    @end
    @if exists(editors/tree-sitter-jake/grammar.js)
        echo "  Tree-sitter:  OK (editors/tree-sitter-jake/)"
    @else
        echo "  Tree-sitter:  NOT CREATED"
    @end
    @if exists(editors/vim-jake/syntax/jake.vim)
        echo "  Vim/Neovim:   OK (editors/vim-jake/)"
    @else
        echo "  Vim/Neovim:   NOT CREATED"
    @end
    @if exists(editors/sublime-jake/Jake.tmLanguage.json)
        echo "  Sublime Text: OK (editors/sublime-jake/)"
    @else
        echo "  Sublime Text: NOT CREATED"
    @end
    @if exists(editors/zed-jake/extension.toml)
        echo "  Zed:          OK (editors/zed-jake/)"
    @else
        echo "  Zed:          NOT CREATED"
    @end
    @if exists(~/.config/helix/runtime/grammars/jake.so)
        echo "  Helix:        INSTALLED (~/.config/helix/)"
    @else
        echo "  Helix:        NOT INSTALLED (run: jake editors.helix-install)"
    @end
    echo ""
    echo "Web Syntax Highlighters:"
    @if exists(editors/prism-jake/index.js)
        echo "  Prism.js:     OK (editors/prism-jake/)"
    @else
        echo "  Prism.js:     NOT CREATED"
    @end
    @if exists(editors/highlightjs-jake/src/languages/jake.js)
        echo "  highlight.js: OK (editors/highlightjs-jake/)"
    @else
        echo "  highlight.js: NOT CREATED"
    @end
    @if exists(editors/shiki-jake/jake.tmLanguage.json)
        echo "  Shiki:        OK (editors/shiki-jake/)"
    @else
        echo "  Shiki:        NOT CREATED"
    @end

@group editors
@desc "Open syntax highlighting demo in browser"
task highlighting-demo:
    @launch editors/highlighting-demo.html

@group editors
@desc "Build minified JS syntax highlighter libraries for CDN"
task build-highlighters:
    @needs npx
    mkdir -p site/public/libs
    # Minify prism-jake (index.js)
    npx --yes terser editors/prism-jake/index.js -o site/public/libs/prism-jake.min.js -c -m
    # Minify highlightjs-jake (src/languages/jake.js)
    npx --yes terser editors/highlightjs-jake/src/languages/jake.js -o site/public/libs/highlightjs-jake.min.js -c -m
    # Copy shiki grammar (JSON doesn't need minification)
    cp editors/shiki-jake/jake.tmLanguage.json site/public/libs/shiki-jake.tmLanguage.json
    echo "Built JS highlighter libs to site/public/libs/"
