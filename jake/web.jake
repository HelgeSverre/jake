# Website related Jake tasks

# Domain for the website
domain = "jakefile.dev"

@group web
@desc "Start website dev server"
task dev: [editors.build-highlighters]
    @cd site
    @needs bun
    bun install
    bun run dev

@group web
@desc "Build website for production"
task build: [editors.build-highlighters]
    @cd site
    @needs bun
    bun install
    bun run build


## todo: variables should expand in desc strings

@group web
@desc "Deploy website to production"
@needs vc "Install Vercel CLI: npm i -g vercel" -> _install-vercel
task deploy: [editors.build-highlighters, _sync-webui]
    @confirm "Deploy to production?"
    @cd site
    vc --prod --yes

@group web
@desc "Preview website deployment"
@needs vc "Install Vercel CLI: npm i -g vercel" -> _install-vercel
task preview: [editors.build-highlighters, _sync-webui]
    @cd site
    vc --yes

# Stage embedded Web UI sources into site/ for Vercel CLI uploads (gitignored in root .gitignore)
@quiet
task _sync-webui:
    mkdir -p site/src/webui-assets
    cp src/webui/index.html src/webui/style.css src/webui/app.js site/src/webui-assets/

# Private helper to install Vercel CLI
@quiet
task _install-vercel:
    npm i -g vercel
