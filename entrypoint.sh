#!/bin/bash
# =============================================================================
# OpenClaw entrypoint — OpenShift-compatible startup script
#
# Responsibilities:
#   1. Bootstrap OPENCLAW_CONFIG_DIR if this is a first run
#   2. Write a minimal .env from injected environment variables
#      (API key + gateway token come from an OpenShift Secret)
#   3. Apply any additional config via the OpenClaw CLI config set command
#   4. exec the gateway process (PID 1)
#
# Environment variables expected (injected by OpenShift Secret):
#   OPENCLAW_GATEWAY_TOKEN  — shared secret for the Control UI
#   OPENCLAW_AI_ENV_VAR     — name of the provider env var (e.g. ANTHROPIC_API_KEY)
#   <PROVIDER>_API_KEY      — the actual API key value
#
# Optional:
#   OPENCLAW_DISABLE_BONJOUR — set to 1 to disable mDNS (default: 1 in containers)
#   OPENCLAW_LOG_LEVEL       — debug | info | warn | error (default: info)
#   OPENCLAW_HTTP_CHAT_COMPLETIONS — 1 enables POST /v1/chat/completions (default off)
#   OPENCLAW_TOOLS_PROFILE / _ALSO_ALLOW / _DENY — tool policy (default: unchanged)
#   OPENCLAW_SKIP_BOOTSTRAP — 1 skips the first-run "what should I call you?" ritual
# =============================================================================

set -euo pipefail

CONFIG_DIR="${OPENCLAW_CONFIG_DIR:-/opt/openclaw/.openclaw}"
WORKSPACE_DIR="${OPENCLAW_WORKSPACE_DIR:-/opt/openclaw/workspace}"
ENV_FILE="${CONFIG_DIR}/.env"
INITIALIZED_FLAG="${CONFIG_DIR}/.initialized"

echo "[entrypoint] Starting OpenClaw gateway..."
echo "[entrypoint] Config dir:    ${CONFIG_DIR}  (HOME=${HOME})"
echo "[entrypoint] Workspace dir: ${WORKSPACE_DIR}"

# ---------------------------------------------------------------------------
# Ensure directories exist and are writable
# The PVC may have been freshly provisioned; subdirs may not exist yet
# ---------------------------------------------------------------------------
mkdir -p "${CONFIG_DIR}" "${WORKSPACE_DIR}"

# ---------------------------------------------------------------------------
# Keep the state directory private
# OpenClaw 2026.12.7+ refuses to start when its state directory is readable or
# writable by group or others ("Client credential directory is unsafe"). On
# OpenShift, the volume's fsGroup makes everything group-writable again at
# every mount, so tighten what this user owns on every start. The playbook
# mounts a subdirectory this user owns; a volume root owned by root can't be
# changed from here, which the warning below explains.
# ---------------------------------------------------------------------------
OPENCLAW_PRIVATE_DIR="${CONFIG_DIR}" node <<'JSEOF'
const fs = require("node:fs");
const path = require("node:path");
const root = process.env.OPENCLAW_PRIVATE_DIR;
const uid = process.getuid();
let fixed = 0;
(function walk(p) {
  let st;
  try { st = fs.lstatSync(p); } catch { return; }
  if (st.isSymbolicLink()) return;
  if (st.uid === uid && (st.mode & 0o077) !== 0) {
    try { fs.chmodSync(p, st.mode & 0o7700); fixed++; } catch {}
  }
  if (st.isDirectory()) {
    let names = [];
    try { names = fs.readdirSync(p); } catch {}
    for (const name of names) walk(path.join(p, name));
  }
})(root);
if (fixed) console.log(`[entrypoint] Made ${fixed} path(s) under ${root} private to this user.`);
const top = fs.statSync(root);
if (top.uid !== uid && (top.mode & 0o022) !== 0 && (top.mode & 0o1000) === 0) {
  console.error(`[entrypoint] WARNING: ${root} is writable by group or others and is owned by ` +
    `UID ${top.uid}, not this user (${uid}), so it can't be made private. OpenClaw 2026.12.7+ ` +
    `will refuse to start. On OpenShift, re-run openclaw-on-ocp.yml: it mounts a private ` +
    `subdirectory of the volume here.`);
}
JSEOF

# ---------------------------------------------------------------------------
# First-run bootstrap
# Write .env only if it doesn't already exist (idempotent across restarts)
# ---------------------------------------------------------------------------
if [[ ! -f "${INITIALIZED_FLAG}" ]]; then
    echo "[entrypoint] First run detected — bootstrapping config..."

    # Require gateway token (not used in trusted-proxy / Log in with OpenShift mode)
    if [[ -z "${OPENCLAW_GATEWAY_TOKEN:-}" && "${OPENCLAW_AUTH_MODE:-token}" != "trusted-proxy" ]]; then
        echo "[entrypoint] ERROR: OPENCLAW_GATEWAY_TOKEN is not set." >&2
        echo "[entrypoint]        Generate one and store it in your OpenShift Secret." >&2
        exit 1
    fi

    # Write the .env file that OpenClaw reads at startup
    # Do NOT clobber if already present (e.g. manual edits persisted on PVC)
    if [[ ! -f "${ENV_FILE}" ]]; then
        cat > "${ENV_FILE}" <<EOF
# OpenClaw runtime environment — written by entrypoint.sh on first run
# This file is persisted on the config PVC. Edit carefully.

OPENCLAW_GATEWAY_TOKEN=${OPENCLAW_GATEWAY_TOKEN:-}
OPENCLAW_DISABLE_BONJOUR=1
NODE_ENV=production
EOF
        echo "[entrypoint] Wrote ${ENV_FILE}"
    fi

    # Run the non-interactive onboard (skips interactive API key prompts;
    # keys are picked up from env vars injected by the OpenShift Secret)
    echo "[entrypoint] Running onboard (non-interactive, local mode)..."
    node /app/dist/index.js onboard \
        --mode local \
        --no-install-daemon \
        --yes 2>&1 || true
    # Note: --yes may not suppress all prompts on every OpenClaw version.
    # If the container hangs on onboard, set OPENCLAW_SKIP_ONBOARD=1 and
    # the block below will skip straight to the gateway start.

    echo "[entrypoint] First-run complete — core config applied after this block."

    touch "${INITIALIZED_FLAG}"
    echo "[entrypoint] Bootstrap complete."
else
    echo "[entrypoint] Config already initialized — skipping bootstrap."
fi

# Log in with OpenShift: OpenClaw refuses to start in trusted-proxy mode if a
# shared token is configured ANYWHERE — including the .env file on the PVC
# written by an earlier token-mode deployment. Strip it on every start.
if [[ "${OPENCLAW_AUTH_MODE:-token}" == "trusted-proxy" && -f "${ENV_FILE}" ]]; then
    if grep -q '^OPENCLAW_GATEWAY_TOKEN=' "${ENV_FILE}"; then
        sed -i '/^OPENCLAW_GATEWAY_TOKEN=/d' "${ENV_FILE}"
        echo "[entrypoint] Removed gateway token from ${ENV_FILE} (trusted-proxy mode)."
    fi
fi

# ---------------------------------------------------------------------------
# Apply core gateway config on EVERY startup — not gated by the initialized
# flag. These calls are idempotent; running them again is safe.
#
# Why not inside the first-run block? If the config set failed silently on
# the first run (swallowed by || true), gateway.mode=local is never written
# and the gateway refuses to start with "Missing config" on every subsequent
# restart. Always applying it here ensures the mode is always set regardless
# of what happened on first boot.
# ---------------------------------------------------------------------------
# Write gateway config directly into openclaw.json via Node.js.
# openclaw config set requires the gateway to already be running,
# so we merge settings into the JSON file directly instead.
# OpenClaw reads this file at startup before accepting connections.
echo "[entrypoint] Writing gateway config to openclaw.json..."

ALLOWED_ORIGINS="[\"http://localhost:18789\",\"http://127.0.0.1:18789\""
if [[ -n "${OPENCLAW_PUBLIC_URL:-}" ]]; then
    ALLOWED_ORIGINS="${ALLOWED_ORIGINS},\"${OPENCLAW_PUBLIC_URL}\""
    echo "[entrypoint] Including ${OPENCLAW_PUBLIC_URL} in controlUi.allowedOrigins"
fi
ALLOWED_ORIGINS="${ALLOWED_ORIGINS}]"
export ALLOWED_ORIGINS

node << 'JSEOF'   # quoted: the script holds literal ${...} (MCP header placeholders) bash must not expand
const fs = require("fs");
// OpenClaw reads config from $HOME/.openclaw/openclaw.json by default.
// OPENCLAW_CONFIG_DIR is our env var for the PVC mount point — same location.
const cfgPath = (process.env.OPENCLAW_CONFIG_DIR || (process.env.HOME + "/.openclaw")) + "/openclaw.json";
let cfg = {};
try { cfg = JSON.parse(fs.readFileSync(cfgPath, "utf8")); } catch(e) {}
cfg.gateway            = cfg.gateway            || {};
cfg.gateway.mode       = "local";
cfg.gateway.bind       = "lan";
cfg.gateway.auth       = cfg.gateway.auth       || {};
cfg.gateway.auth.token = process.env.OPENCLAW_GATEWAY_TOKEN || cfg.gateway.auth.token;
cfg.gateway.controlUi  = cfg.gateway.controlUi  || {};
cfg.gateway.controlUi.allowedOrigins = JSON.parse(process.env.ALLOWED_ORIGINS);

// Accepts a JSON array or a comma-separated list (Ansible passes CSV)
function envList(name, dflt) {
  const v = (process.env[name] || "").trim();
  if (!v) return dflt;
  if (v.charAt(0) === "[") return JSON.parse(v);
  return v.split(",").map(function (x) { return x.trim(); }).filter(Boolean);
}

// OpenClaw 2.0 requires trustedProxies when running behind a reverse proxy.
// On OpenShift the HAProxy router terminates TLS and forwards traffic to the
// pod, so the gateway sees the request's source IP as a cluster-internal
// address, not the real client. Without trustedProxies, OpenClaw 2.0 fails
// closed with "proxy_attribution_required" (anti-spoofing for X-Forwarded-*).
// We trust the pod/service network CIDRs the router forwards from. Auth stays
// token-based (not trusted-proxy mode); this only enables safe forwarded-header
// handling. Override with OPENCLAW_TRUSTED_PROXIES (JSON array) if your cluster
// uses non-default network ranges.
cfg.gateway.trustedProxies = envList("OPENCLAW_TRUSTED_PROXIES", ["10.0.0.0/8","172.16.0.0/12","100.64.0.0/10"]);

// ---------------------------------------------------------------------------
// Authentication mode
//   token         (default) shared gateway token + device pairing
//   trusted-proxy "Log in with OpenShift": an oauth-proxy sidecar in this pod
//                 authenticates the user against the cluster OAuth server and
//                 forwards X-Forwarded-User over loopback. The gateway trusts
//                 identity headers ONLY from 127.0.0.1/::1, so nothing else on
//                 the pod network can impersonate a user. OpenClaw forbids a
//                 shared token in this mode, so it is removed.
// ---------------------------------------------------------------------------
const authMode = process.env.OPENCLAW_AUTH_MODE || "token";
if (authMode === "trusted-proxy") {
  const tp = {
    userHeader:        process.env.OPENCLAW_TRUSTED_PROXY_USER_HEADER || "x-forwarded-user",
    allowLoopback:     true,
    deviceAutoApprove: { enabled: true }
  };
  const allowUsers = envList("OPENCLAW_TRUSTED_PROXY_ALLOW_USERS", []);
  if (allowUsers.length > 0) tp.allowUsers = allowUsers;
  const auth = { mode: "trusted-proxy", trustedProxy: tp };
  const adminUsers = envList("OPENCLAW_ADMIN_USERS", []);
  if (adminUsers.length > 0) {
    auth.identityScopes = {};
    adminUsers.forEach(function (u) { auth.identityScopes[u] = ["operator.admin"]; });
  }
  // Local-direct password for in-pod CLI calls (oc exec ... openclaw ...)
  if (process.env.OPENCLAW_GATEWAY_PASSWORD) auth.password = process.env.OPENCLAW_GATEWAY_PASSWORD;
  cfg.gateway.auth           = auth;
  cfg.gateway.trustedProxies = ["127.0.0.1/32", "::1/128"];
  console.log("[entrypoint] Auth mode: trusted-proxy (Log in with OpenShift); admins: " +
              (adminUsers.length ? adminUsers.join(", ") : "none"));
} else {
  // Token mode — also cleans up trusted-proxy settings left on the PVC
  cfg.gateway.auth.mode = "token";
  delete cfg.gateway.auth.trustedProxy;
  delete cfg.gateway.auth.identityScopes;
  delete cfg.gateway.auth.password;
}

// OpenAI-compatible HTTP API (POST /v1/chat/completions), for an app-side
// backend such as a reverse proxy. Off unless OPENCLAW_HTTP_CHAT_COMPLETIONS=1
// (and written false otherwise, so turning it off sticks on a reused PVC).
// Its bearer is the gateway token, which OpenClaw treats as full operator
// access: only expose it through a proxy that holds the token server-side.
cfg.gateway.http           = cfg.gateway.http           || {};
cfg.gateway.http.endpoints = cfg.gateway.http.endpoints || {};
cfg.gateway.http.endpoints.chatCompletions = {
  enabled: process.env.OPENCLAW_HTTP_CHAT_COMPLETIONS === "1",
};

// Tool policy (tools.profile / tools.alsoAllow / tools.deny), for agents that
// should only use a few tools, such as a wall's Q&A agent that needs its MCP
// data tools but not a shell. Unset leaves the config as it is; set
// OPENCLAW_TOOLS_PROFILE=full to go back to everything.
//   OPENCLAW_TOOLS_PROFILE     minimal | coding | messaging | full
//   OPENCLAW_TOOLS_ALSO_ALLOW  comma list added to the profile (e.g. bundle-mcp)
//   OPENCLAW_TOOLS_DENY        comma list removed (e.g. gateway)
{
  const list = (v) => (v || "").split(",").map((s) => s.trim()).filter(Boolean);
  const profile = (process.env.OPENCLAW_TOOLS_PROFILE || "").trim();
  if (profile) {
    if (["minimal", "coding", "messaging", "full"].includes(profile)) {
      cfg.tools = cfg.tools || {};
      cfg.tools.profile = profile;
      delete cfg.tools.allow; // can't be combined with alsoAllow
      const alsoAllow = list(process.env.OPENCLAW_TOOLS_ALSO_ALLOW);
      const deny = list(process.env.OPENCLAW_TOOLS_DENY);
      if (alsoAllow.length) cfg.tools.alsoAllow = alsoAllow; else delete cfg.tools.alsoAllow;
      if (deny.length) cfg.tools.deny = deny; else delete cfg.tools.deny;
      console.log(`[entrypoint] Tool policy: profile ${profile}` +
        (alsoAllow.length ? `, also ${alsoAllow.join(", ")}` : "") +
        (deny.length ? `, minus ${deny.join(", ")}` : ""));
    } else {
      console.warn(`[entrypoint] WARNING: OPENCLAW_TOOLS_PROFILE=${profile} is not minimal, coding, messaging or full; ignoring it`);
    }
  }
}

// Set the default model from the OPENCLAW_DEFAULT_MODEL env var.
// This ensures the agent uses the provider configured via Ansible
// (e.g. anthropic/claude-sonnet-4-6) rather than whatever onboard picked.
const defaultModel = process.env.OPENCLAW_DEFAULT_MODEL || "";
if (defaultModel) {
  cfg.agents         = cfg.agents         || {};
  cfg.agents.defaults = cfg.agents.defaults || {};
  cfg.agents.defaults.model = cfg.agents.defaults.model || {};
  cfg.agents.defaults.model.primary = defaultModel;
  // OpenClaw 2.x: agents.defaults.models is a legacy allowlist that restricts
  // model overrides. Drop it (also cleans configs persisted on the PVC by
  // older images) — no modelPolicy means any configured model is allowed.
  delete cfg.agents.defaults.models;
  console.log("[entrypoint] Default model set to: " + defaultModel);
}

// Skip OpenClaw's first-run identity ritual. A brand-new workspace gets a
// BOOTSTRAP.md that has the agent ask what to call it before anything else,
// which an app-facing agent (e.g. World Monitor's Ask) should never do.
// agents.defaults.skipBootstrap stops OpenClaw seeding it; the startup step
// below removes one an earlier run already seeded. Unset leaves it as is.
if (process.env.OPENCLAW_SKIP_BOOTSTRAP === "1") {
  cfg.agents          = cfg.agents          || {};
  cfg.agents.defaults = cfg.agents.defaults || {};
  cfg.agents.defaults.skipBootstrap = true;
  console.log("[entrypoint] First-run identity ritual (BOOTSTRAP.md) disabled");
}

// ---------------------------------------------------------------------------
// Internal LLM (OpenAI-compatible) override
// When OPENCLAW_OPENAI_BASE_URL and OPENCLAW_OPENAI_MODEL are both set,
// register a custom "internal-llm" provider and make it the primary model.
// This lets users point at vLLM, Ollama, RHOAI KServe, or any other
// OpenAI-compatible endpoint without rebuilding the image.
// ---------------------------------------------------------------------------
const internalUrl   = process.env.OPENCLAW_OPENAI_BASE_URL || "";
const internalModel = process.env.OPENCLAW_OPENAI_MODEL    || "";
const internalKey   = process.env.OPENCLAW_OPENAI_API_KEY  || "ignored";

if (internalUrl && internalModel) {
  cfg.models                   = cfg.models                   || {};
  cfg.models.providers         = cfg.models.providers         || {};
  cfg.models.providers["internal-llm"] = {
    baseUrl: internalUrl,
    api:     "openai-completions",
    apiKey:  internalKey,
    models:  [{ id: internalModel, name: internalModel }]
  };
  cfg.agents                              = cfg.agents                              || {};
  cfg.agents.defaults                     = cfg.agents.defaults                     || {};
  cfg.agents.defaults.model               = cfg.agents.defaults.model               || {};
  cfg.agents.defaults.model.primary       = "internal-llm/" + internalModel;
  // OpenClaw 2.x: agents.defaults.models is a legacy allowlist that restricts
  // model overrides. Drop it (also cleans configs persisted on the PVC by
  // older images) — no modelPolicy means any configured model is allowed.
  delete cfg.agents.defaults.models;
  console.log("[entrypoint] Internal LLM configured: " + internalUrl);
  console.log("[entrypoint] Primary model overridden to: internal-llm/" + internalModel);
}

// ---------------------------------------------------------------------------
// MCP servers
// OPENCLAW_MCP_SERVERS is a JSON object from Ansible (openclaw_mcp_servers):
//   { name: { url, transport, headerName, keyEnv, toolInclude[],
//             requestTimeoutMs, connectionTimeoutMs } }
// Each entry becomes mcp.servers.<name> in openclaw.json. The API key is NOT
// in the spec: keyEnv names an env var (OPENCLAW_MCP_KEY_<NAME>) delivered by
// the openclaw-credentials Secret, and the header is written as the literal
// "${OPENCLAW_MCP_KEY_<NAME>}" so OpenClaw resolves it at runtime — the key
// never lands in openclaw.json on the PVC.
// Servers managed here are tagged so re-runs can remove ones no longer
// declared without touching servers added by hand in the Control UI.
// ---------------------------------------------------------------------------
let mcpSpec = {};
try { mcpSpec = JSON.parse(process.env.OPENCLAW_MCP_SERVERS || "{}"); } catch (e) {
  console.warn("[entrypoint] OPENCLAW_MCP_SERVERS is not valid JSON — ignoring: " + e.message);
}
cfg.mcp         = cfg.mcp         || {};
cfg.mcp.servers = cfg.mcp.servers || {};
for (const [name, s] of Object.entries(cfg.mcp.servers)) {
  if (s && s._managedBy === "openclaw-on-openshift" && !mcpSpec[name]) {
    delete cfg.mcp.servers[name];
    console.log("[entrypoint] MCP server removed (no longer declared): " + name);
  }
}
for (const [name, s] of Object.entries(mcpSpec)) {
  if (!s || !s.url) continue;
  const entry = {
    _managedBy: "openclaw-on-openshift",
    url: s.url,
    transport: s.transport || "streamable-http",
    enabled: true,
    connectionTimeoutMs: s.connectionTimeoutMs || 5000,
    requestTimeoutMs: s.requestTimeoutMs || 20000,
  };
  if (s.headerName && s.keyEnv) {
    if (!process.env[s.keyEnv]) {
      console.warn("[entrypoint] MCP server " + name + ": " + s.keyEnv + " is not set — the server will be configured but calls will fail auth");
    }
    entry.headers = { [s.headerName]: "${" + s.keyEnv + "}" };
  }
  if (Array.isArray(s.toolInclude) && s.toolInclude.length) {
    entry.toolFilter = { include: s.toolInclude };
  }
  cfg.mcp.servers[name] = entry;
  console.log("[entrypoint] MCP server configured: " + name + " -> " + s.url
    + (entry.toolFilter ? " (tools: " + s.toolInclude.join(", ") + ")" : ""));
}
if (Object.keys(cfg.mcp.servers).length === 0) delete cfg.mcp;

fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2));
console.log("[entrypoint] openclaw.json written.");
// Log the effective config with secrets redacted (gateway token, provider keys)
const redacted = JSON.parse(JSON.stringify({gateway: cfg.gateway, agents: cfg.agents}));
if (redacted.gateway && redacted.gateway.auth) {
  if (redacted.gateway.auth.token)    redacted.gateway.auth.token    = "***redacted***";
  if (redacted.gateway.auth.password) redacted.gateway.auth.password = "***redacted***";
}
console.log(JSON.stringify(redacted, null, 2));
JSEOF

# ---------------------------------------------------------------------------
# Apply channel configuration (idempotent on every start)
#
# The channel ConfigMap is mounted at $OPENCLAW_CHANNEL_CONFIG_PATH.
# It contains the channels.* config structure with ${ENV_VAR} placeholders
# that OpenClaw resolves at startup from the injected Secret env vars.
# We apply it every time (not just on first run) so that playbook changes
# take effect on pod restart without needing to delete the .initialized flag.
# ---------------------------------------------------------------------------
CHANNEL_CONFIG_PATH="${OPENCLAW_CHANNEL_CONFIG_PATH:-}"

if [[ -n "${CHANNEL_CONFIG_PATH}" && -f "${CHANNEL_CONFIG_PATH}" ]]; then
    echo "[entrypoint] Applying channel configuration from ${CHANNEL_CONFIG_PATH}..."

    # Read the JSON and pass it to config set as a single-path merge
    # openclaw config set --path channels --value '<json>' merges the
    # channels block into the live config without clobbering other keys.
    CHANNELS_JSON=$(node -e "
        const fs = require('fs');
        const cfg = JSON.parse(fs.readFileSync('${CHANNEL_CONFIG_PATH}', 'utf8'));
        // Flatten to batch-json array: [{path, value}, ...]
        const items = Object.entries(cfg.channels || {}).map(([id, val]) => ({
            path: 'channels.' + id,
            value: val
        }));
        process.stdout.write(JSON.stringify(items));
    " 2>/dev/null) || true

    if [[ -n "${CHANNELS_JSON}" && "${CHANNELS_JSON}" != "[]" ]]; then
        node /app/dist/index.js config set --batch-json "${CHANNELS_JSON}" 2>&1 \
            && echo "[entrypoint] Channel config applied." \
            || echo "[entrypoint] WARNING: channel config set returned non-zero — check config syntax."
    else
        echo "[entrypoint] No channel entries found in config file — skipping."
    fi
else
    echo "[entrypoint] No channel config path set — running gateway-only (no messaging channels)."
fi

# A workspace seeded before OPENCLAW_SKIP_BOOTSTRAP was set still has its
# BOOTSTRAP.md; OpenClaw runs the ritual while that file exists.
if [[ "${OPENCLAW_SKIP_BOOTSTRAP:-}" == "1" && -f "${WORKSPACE_DIR}/BOOTSTRAP.md" ]]; then
    rm -f "${WORKSPACE_DIR}/BOOTSTRAP.md" \
        && echo "[entrypoint] Removed ${WORKSPACE_DIR}/BOOTSTRAP.md (first-run ritual skipped)."
fi

# ---------------------------------------------------------------------------
# Start the gateway (replaces this shell process as PID 1)
# ---------------------------------------------------------------------------
echo "[entrypoint] Launching OpenClaw gateway on port 18789..."
# trusted-proxy mode refuses to start if a shared token is present in the env
if [[ "${OPENCLAW_AUTH_MODE:-token}" == "trusted-proxy" ]]; then
    unset OPENCLAW_GATEWAY_TOKEN
fi
exec node /app/dist/index.js gateway --allow-unconfigured
