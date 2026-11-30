FROM node:22-bookworm

RUN apt-get update && apt-get install -y --no-install-recommends \
    git python3 python3-pip python3-venv tmux ca-certificates \
    libgtk-3-0 libdbus-glib-1-2 libxt6 libasound2 libnss3 libnspr4 \
    libx11-xcb1 libxcomposite1 libxdamage1 libxfixes3 libxrandr2 \
    libgbm1 libpango-1.0-0 libcairo2 libatk1.0-0 libatk-bridge2.0-0 \
    libcups2 libxkbcommon0 fonts-liberation xvfb \
    && rm -rf /var/lib/apt/lists/*

COPY --from=ghcr.io/astral-sh/uv:latest /uv /usr/local/bin/uv

COPY requirements.txt /tmp/requirements.txt
RUN uv python install 3.12 \
    && uv venv --python 3.12 /opt/venv \
    && uv pip install --python /opt/venv/bin/python --no-cache -r /tmp/requirements.txt \
    && rm -f /tmp/requirements.txt
ENV PATH="/opt/venv/bin:$PATH"

RUN npm install -g cline camoufox-agent @upstash/context7-mcp mcp-searxng \
    && camoufox-agent-fetch

# Patch camoufox-agent for internal:true Docker networks without external DNS:
# - policy.js: allow unresolved external hostnames when CAMOUFOX_MCP_NETWORK_SANDBOX=1 + proxy
#   (Squid resolves DNS and enforces localnet ACL; localhost/private IPs//etc/hosts stay blocked)
# - browser-options.js: inject CAMOUFOX_DEFAULT_PROXY when tool input omits proxy
RUN node -e ' \
  const fs = require("fs"); \
  const patch = (file, from, to) => { \
    const src = fs.readFileSync(file, "utf8"); \
    if (!src.includes(from)) throw new Error("Pattern not found in " + file); \
    fs.writeFileSync(file, src.replace(from, to)); \
  }; \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/policy.js", \
    "    catch {\n        throw new Error(\"Could not resolve URL host.\");\n    }", \
    "    catch {\n        if (process.env.CAMOUFOX_MCP_NETWORK_SANDBOX === \"1\" && (process.env.CAMOUFOX_DEFAULT_PROXY || process.env.HTTPS_PROXY || process.env.HTTP_PROXY)) {\n            return parsed;\n        }\n        throw new Error(\"Could not resolve URL host.\");\n    }" \
  ); \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/browser-options.js", \
    "export async function validateBrowserOptionsInput(input) {\n    await validateProxyConfig(input.proxy);", \
    "export async function validateBrowserOptionsInput(input) {\n    if (!input.proxy && process.env.CAMOUFOX_DEFAULT_PROXY) {\n        input.proxy = process.env.CAMOUFOX_DEFAULT_PROXY;\n    }\n    await validateProxyConfig(input.proxy);" \
  ); \
  patch( \
    "/usr/local/lib/node_modules/camoufox-agent/dist/browser-options.js", \
    "        proxy: input.proxy,", \
    "        proxy: input.proxy ?? (process.env.CAMOUFOX_DEFAULT_PROXY || undefined)," \
  ); \
'

ENV VIRTUAL_ENV="/opt/venv" \
    LANG="C.UTF-8" \
    LC_ALL="C.UTF-8"

WORKDIR /workspace
CMD ["tail", "-f", "/dev/null"]
