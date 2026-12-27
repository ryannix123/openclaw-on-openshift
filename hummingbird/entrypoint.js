// =============================================================================
// OpenClaw on OpenShift — Node.js Entrypoint
// File: hummingbird/entrypoint.js
//
// Distroless runtime has no shell, so the entrypoint must be a Node.js script.
// Mirrors the logic in ../entrypoint.sh for the UBI 10 variant.
//
// Responsibilities:
//   1. Ensure config and workspace directories exist
//   2. Bootstrap config on first run (write .env, run onboard)
//   3. Write openclaw.json on every start with gateway mode, bind, auth,
//      allowedOrigins, default model, and optional internal-LLM override
//   4. Apply channel configuration from ConfigMap if present
//   5. Spawn the gateway process and forward signals (SIGTERM/SIGINT)
//
// Environment variables (injected by OpenShift Secret + Deployment):
//   OPENCLAW_GATEWAY_TOKEN    — shared secret for the Control UI
//   OPENCLAW_CONFIG_DIR       — config PVC mount (/opt/openclaw/.openclaw)
//   OPENCLAW_WORKSPACE_DIR    — workspace PVC mount (/opt/openclaw/workspace)
//   OPENCLAW_PUBLIC_URL       — Route HTTPS URL added to allowedOrigins
//   OPENCLAW_DEFAULT_MODEL    — e.g. "anthropic/claude-sonnet-4-6"
//   OPENCLAW_HTTP_CHAT_COMPLETIONS — 1 enables POST /v1/chat/completions (default off)
//   OPENCLAW_SKIP_BOOTSTRAP   — 1 skips the first-run "what should I call you?" ritual
//   OPENCLAW_TOOLS_PROFILE / _ALSO_ALLOW / _DENY — tool policy (default: unchanged)
//   OPENCLAW_OPENAI_BASE_URL  — optional: OpenAI-compatible endpoint URL
//   OPENCLAW_OPENAI_MODEL     — optional: model ID for the custom endpoint
//   OPENCLAW_OPENAI_API_KEY   — optional: API key (defaults to "ignored")
//   OPENCLAW_CHANNEL_CONFIG_PATH — path to channels-config.json ConfigMap
// =============================================================================

import { chmodSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { spawn, spawnSync } from "node:child_process";
import { join } from "node:path";

const APP            = "/app/dist/index.js";
const CONFIG_DIR     = process.env.OPENCLAW_CONFIG_DIR    || "/opt/openclaw/.openclaw";
const WORKSPACE_DIR  = process.env.OPENCLAW_WORKSPACE_DIR || "/opt/openclaw/workspace";
const CONFIG_FILE    = join(CONFIG_DIR, "openclaw.json");
const ENV_FILE       = join(CONFIG_DIR, ".env");
const INIT_FLAG      = join(CONFIG_DIR, ".initialized");

const log  = (msg) => process.stdout.write(`[entrypoint] ${msg}\n`);
const warn = (msg) => process.stderr.write(`[entrypoint] WARNING: ${msg}\n`);
const die  = (msg) => { process.stderr.write(`[entrypoint] ERROR: ${msg}\n`); process.exit(1); };

// ---------------------------------------------------------------------------
// 1. Ensure directories exist
// ---------------------------------------------------------------------------
log("Starting OpenClaw gateway...");
log(`Config dir    : ${CONFIG_DIR}  (HOME=${process.env.HOME})`);
log(`Workspace dir : ${WORKSPACE_DIR}`);

mkdirSync(CONFIG_DIR,    { recursive: true });
mkdirSync(WORKSPACE_DIR, { recursive: true });

// Keep the state directory private. OpenClaw 2026.12.7+ refuses to start when
// its state directory is readable or writable by group or others. On OpenShift
// the volume's fsGroup makes everything group-writable again at every mount,
// so tighten what this user owns on every start. The playbook mounts a
// subdirectory this user owns; a volume root owned by root can't be changed.
{
  const uid = process.getuid();
  let fixed = 0;
  const walk = (p) => {
    let st;
    try { st = lstatSync(p); } catch { return; }
    if (st.isSymbolicLink()) return;
    if (st.uid === uid && (st.mode & 0o077) !== 0) {
      try { chmodSync(p, st.mode & 0o7700); fixed++; } catch {}
    }
    if (st.isDirectory()) {
      let names = [];
      try { names = readdirSync(p); } catch {}
      for (const name of names) walk(join(p, name));
    }
  };
  walk(CONFIG_DIR);
  if (fixed) log(`Made ${fixed} path(s) under ${CONFIG_DIR} private to this user.`);
  const top = statSync(CONFIG_DIR);
  if (top.uid !== uid && (top.mode & 0o022) !== 0 && (top.mode & 0o1000) === 0) {
    console.error(`[entrypoint] WARNING: ${CONFIG_DIR} is writable by group or others and is owned by ` +
      `UID ${top.uid}, not this user (${uid}), so it can't be made private. OpenClaw 2026.12.7+ ` +
      `will refuse to start. On OpenShift, re-run openclaw-on-ocp.yml: it mounts a private ` +
      `subdirectory of the volume here.`);
  }
}

// ---------------------------------------------------------------------------
// 2. First-run bootstrap
// ---------------------------------------------------------------------------
if (!existsSync(INIT_FLAG)) {
  log("First run detected — bootstrapping config...");

  const token = process.env.OPENCLAW_GATEWAY_TOKEN || "";
  const ssoMode = (process.env.OPENCLAW_AUTH_MODE || "token") === "trusted-proxy";
  if (!token && !ssoMode) {
    die("OPENCLAW_GATEWAY_TOKEN is not set. Generate one and store it in your OpenShift Secret.");
  }

  if (!existsSync(ENV_FILE)) {
    writeFileSync(ENV_FILE, [
      "# OpenClaw runtime environment — written by entrypoint.js on first run",
      ...(token ? [`OPENCLAW_GATEWAY_TOKEN=${token}`] : []),
      "OPENCLAW_DISABLE_BONJOUR=1",
      "NODE_ENV=production",
      "",
    ].join("\n"));
    log(`Wrote ${ENV_FILE}`);
  }

  log("Running onboard (non-interactive, local mode)...");
  spawnSync("node", [APP, "onboard", "--mode", "local", "--no-install-daemon", "--yes"], {
    stdio: "inherit",
  });

  writeFileSync(INIT_FLAG, "");
  log("First-run bootstrap complete.");
} else {
  log("Config already initialized — skipping bootstrap.");
}

// Log in with OpenShift: OpenClaw refuses to start in trusted-proxy mode if a
// shared token is configured anywhere — including the .env file on the PVC
// written by an earlier token-mode deployment. Strip it on every start.
if ((process.env.OPENCLAW_AUTH_MODE || "token") === "trusted-proxy" && existsSync(ENV_FILE)) {
  const envText = readFileSync(ENV_FILE, "utf8");
  if (/^OPENCLAW_GATEWAY_TOKEN=/m.test(envText)) {
    writeFileSync(ENV_FILE, envText.split("\n").filter((l) => !l.startsWith("OPENCLAW_GATEWAY_TOKEN=")).join("\n"));
    log(`Removed gateway token from ${ENV_FILE} (trusted-proxy mode).`);
  }
}

// ---------------------------------------------------------------------------
// 3. Write gateway config on every startup (idempotent)
// ---------------------------------------------------------------------------
log("Writing gateway config to openclaw.json...");

const allowedOrigins = [
  "http://localhost:18789",
  "http://127.0.0.1:18789",
];
const publicUrl = process.env.OPENCLAW_PUBLIC_URL || "";
if (publicUrl) {
  allowedOrigins.push(publicUrl);
  log(`Including ${publicUrl} in controlUi.allowedOrigins`);
}

let cfg = {};
try {
  cfg = JSON.parse(readFileSync(CONFIG_FILE, "utf8"));
} catch {
  // First run or missing file — start fresh
}

// Gateway settings
cfg.gateway                          = cfg.gateway                          || {};
cfg.gateway.mode                     = "local";
cfg.gateway.bind                     = "lan";
cfg.gateway.auth                     = cfg.gateway.auth                     || {};
cfg.gateway.auth.token               = process.env.OPENCLAW_GATEWAY_TOKEN || cfg.gateway.auth.token;
cfg.gateway.controlUi                = cfg.gateway.controlUi                || {};
cfg.gateway.controlUi.allowedOrigins = allowedOrigins;

// Accepts a JSON array or a comma-separated list (Ansible passes CSV)
function envList(name, dflt) {
  const v = (process.env[name] || "").trim();
  if (!v) return dflt;
  if (v.charAt(0) === "[") return JSON.parse(v);
  return v.split(",").map(function (x) { return x.trim(); }).filter(Boolean);
}

// OpenClaw 2.0 requires trustedProxies when running behind a reverse proxy.
// On OpenShift the HAProxy router terminates TLS and forwards to the pod, so
// the gateway sees a cluster-internal source IP rather than the real client.
// Without this, OpenClaw 2.0 fails closed with "proxy_attribution_required".
// Auth stays token-based; this only enables safe X-Forwarded-* handling.
// Override with OPENCLAW_TRUSTED_PROXIES (JSON array) for non-default CIDRs.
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
  log("Auth mode: trusted-proxy (Log in with OpenShift); admins: " +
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
      log(`Tool policy: profile ${profile}` +
        (alsoAllow.length ? `, also ${alsoAllow.join(", ")}` : "") +
        (deny.length ? `, minus ${deny.join(", ")}` : ""));
    } else {
      console.warn(`[entrypoint] WARNING: OPENCLAW_TOOLS_PROFILE=${profile} is not minimal, coding, messaging or full; ignoring it`);
    }
  }
}

// Default model from ai_provider mapping
const defaultModel = process.env.OPENCLAW_DEFAULT_MODEL || "";
if (defaultModel) {
  cfg.agents                              = cfg.agents                              || {};
  cfg.agents.defaults                     = cfg.agents.defaults                     || {};
  cfg.agents.defaults.model               = cfg.agents.defaults.model               || {};
  cfg.agents.defaults.model.primary       = defaultModel;
  // OpenClaw 2.x: agents.defaults.models is a legacy allowlist that restricts
  // model overrides. Drop it (also cleans configs persisted on the PVC by
  // older images) — no modelPolicy means any configured model is allowed.
  delete cfg.agents.defaults.models;
  log(`Default model set to: ${defaultModel}`);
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
  log("First-run identity ritual (BOOTSTRAP.md) disabled");
  // A workspace seeded before this was set still has its BOOTSTRAP.md.
  const bootstrapFile = `${WORKSPACE_DIR}/BOOTSTRAP.md`;
  if (existsSync(bootstrapFile)) {
    rmSync(bootstrapFile, { force: true });
    log(`Removed ${bootstrapFile} (first-run ritual skipped)`);
  }
}

// ---------------------------------------------------------------------------
// Internal LLM (OpenAI-compatible) override
// When OPENCLAW_OPENAI_BASE_URL and OPENCLAW_OPENAI_MODEL are both set,
// register a custom "internal-llm" provider and make it the primary model.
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
    models:  [{ id: internalModel, name: internalModel }],
  };
  cfg.agents                              = cfg.agents                              || {};
  cfg.agents.defaults                     = cfg.agents.defaults                     || {};
  cfg.agents.defaults.model               = cfg.agents.defaults.model               || {};
  cfg.agents.defaults.model.primary       = `internal-llm/${internalModel}`;
  // OpenClaw 2.x: agents.defaults.models is a legacy allowlist that restricts
  // model overrides. Drop it (also cleans configs persisted on the PVC by
  // older images) — no modelPolicy means any configured model is allowed.
  delete cfg.agents.defaults.models;
  log(`Internal LLM configured: ${internalUrl}`);
  log(`Primary model overridden to: internal-llm/${internalModel}`);
}

writeFileSync(CONFIG_FILE, JSON.stringify(cfg, null, 2));
log("openclaw.json written OK.");

// ---------------------------------------------------------------------------
// 4. Apply channel configuration (idempotent on every start)
// ---------------------------------------------------------------------------
const channelConfigPath = process.env.OPENCLAW_CHANNEL_CONFIG_PATH || "";
if (channelConfigPath && existsSync(channelConfigPath)) {
  log(`Applying channel configuration from ${channelConfigPath}...`);
  try {
    const channelCfg = JSON.parse(readFileSync(channelConfigPath, "utf8"));
    const batchJson  = Object.entries(channelCfg.channels || {}).map(([id, val]) => ({
      path:  `channels.${id}`,
      value: val,
    }));

    if (batchJson.length > 0) {
      const result = spawnSync(
        "node",
        [APP, "config", "set", "--batch-json", JSON.stringify(batchJson)],
        { stdio: "inherit" }
      );
      if (result.status === 0) {
        log("Channel config applied.");
      } else {
        warn("channel config set returned non-zero — check config syntax.");
      }
    } else {
      log("No channel entries found in config file — skipping.");
    }
  } catch (err) {
    warn(`Could not apply channel config: ${err.message}`);
  }
} else {
  log("No channel config path set — running gateway-only (no messaging channels).");
}

// ---------------------------------------------------------------------------
// 5. Launch the gateway with signal forwarding for clean K8s shutdown
// ---------------------------------------------------------------------------
log("Launching OpenClaw gateway on port 18789...");

// trusted-proxy mode refuses to start if a shared token is present in the env
const gatewayEnv = { ...process.env };
if (authMode === "trusted-proxy") delete gatewayEnv.OPENCLAW_GATEWAY_TOKEN;

const gateway = spawn("node", [APP, "gateway", "--allow-unconfigured"], {
  stdio: "inherit",
  env: gatewayEnv,
});

process.on("SIGTERM", () => {
  log("Received SIGTERM — forwarding to gateway...");
  gateway.kill("SIGTERM");
});

process.on("SIGINT", () => {
  log("Received SIGINT — forwarding to gateway...");
  gateway.kill("SIGINT");
});

gateway.on("error", (err) => {
  warn(`Failed to start gateway: ${err.message}`);
  process.exit(1);
});

gateway.on("exit", (code, signal) => {
  log(`Gateway exited — code=${code ?? "null"} signal=${signal ?? "null"}`);
  process.exit(code ?? 0);
});
