#!/bin/bash
set -e

echo "=================================================="
echo " ⚡ Installing MinxPanel Mobile Pro v5.9 Anti-Crash"
echo "=================================================="

BASE_DIR="/data"
if [ ! -w "/" ] && [ -w "$HOME" ]; then
  BASE_DIR="$HOME/minxpanel_data"
fi
if [ -d "/data" ] && [ -w "/data" ]; then
  BASE_DIR="/data"
fi

if ! command -v node >/dev/null 2>&1; then
  echo "[0/6] Installing Node.js v20 Binary..."
  curl -sL https://nodejs.org/dist/v20.18.0/node-v20.18.0-linux-x64.tar.xz | tar -xJ -C /usr/local --strip-components=1 2>/dev/null || \
  (curl -sL https://deb.nodesource.com/setup_20.x | bash - && apt-get install -y nodejs)
fi

mkdir -p "$BASE_DIR/panel" "$BASE_DIR/server/plugins" "$BASE_DIR/server/plugins_old_backup" "$BASE_DIR/backups" "$BASE_DIR/java" "$BASE_DIR/tunnels" "$BASE_DIR/tmp/uploads"

# 1. Install Java 25 (or fallback to system Java)
JAVA_BIN="$BASE_DIR/java/jdk25/bin/java"
if [ ! -x "$JAVA_BIN" ]; then
  echo "[1/6] Downloading Java 25..."
  rm -rf "$BASE_DIR/java/"*
  curl -sL "https://download.oracle.com/java/25/latest/jdk-25_linux-x64_bin.tar.gz" -o /tmp/jdk25.tar.gz
  tar -xzf /tmp/jdk25.tar.gz -C "$BASE_DIR/java"
  mv "$BASE_DIR/java"/jdk-25* "$BASE_DIR/java/jdk25" 2>/dev/null || true
  rm -f /tmp/jdk25.tar.gz
fi
if [ ! -x "$JAVA_BIN" ] && command -v java >/dev/null 2>&1; then
  JAVA_BIN=$(command -v java)
fi

# 2. Auto-Fetch Latest PaperMC 26.3 if missing
echo "[2/6] Checking PaperMC 26.3..."
if [ ! -s "$BASE_DIR/server/server.jar" ]; then
  BUILD=$(curl -s "https://api.papermc.io/v2/projects/paper/versions/26.3" | grep -o '"builds":\[[^]]*\]' | grep -o '[0-9]*' | tail -1)
  if [ -n "$BUILD" ]; then
    curl -sL "https://api.papermc.io/v2/projects/paper/versions/26.3/builds/${BUILD}/downloads/paper-26.3-${BUILD}.jar" -o "$BASE_DIR/server/server.jar"
  fi
fi
echo "eula=true" > "$BASE_DIR/server/eula.txt"

# 3. Install Panel Dependencies
echo "[3/6] Installing Panel Packages..."
cd "$BASE_DIR/panel"
cat << 'EOF_PKG' > "$BASE_DIR/panel/package.json"
{
  "name": "minxpanel-mobile-pro",
  "version": "5.9.0",
  "dependencies": {
    "express": "^4.18.2",
    "multer": "^1.4.5-lts.1",
    "adm-zip": "^0.5.10"
  }
}
EOF_PKG
npm install --silent

# 4. Default Config
if [ ! -f "$BASE_DIR/panel/config.json" ]; then
cat << EOF_CFG > "$BASE_DIR/panel/config.json"
{
  "ram": "6600M",
  "javaPath": "$JAVA_BIN",
  "mcVersion": "26.3",
  "port": 25567,
  "playitKey": "",
  "minekubeToken": ""
}
EOF_CFG
fi

# 5. Write Backend (server.js)
echo "[4/6] Writing MinxPanel v5.9 Anti-Crash Backend..."
cat << 'EOF_SRV' > "$BASE_DIR/panel/server.js"
const express = require("express");
const fs = require("fs");
const path = require("path");
const { spawn, execSync } = require("child_process");
const multer = require("multer");
const AdmZip = require("adm-zip");

const app = express();
app.use(express.json({ limit: "50mb" }));
app.use(express.urlencoded({ extended: true, limit: "50mb" }));

const PANEL_DIR = __dirname;
const BASE_DIR = path.dirname(PANEL_DIR);
const SERVER_DIR = path.join(BASE_DIR, "server");
const PLUGINS_DIR = path.join(SERVER_DIR, "plugins");
const PLUGINS_OLD_BACKUP_DIR = path.join(SERVER_DIR, "plugins_old_backup");
const BACKUP_DIR = path.join(BASE_DIR, "backups");
const TUNNEL_DIR = path.join(BASE_DIR, "tunnels");
const UPLOAD_TMP_DIR = path.join(BASE_DIR, "tmp", "uploads");
const CONFIG_FILE = path.join(PANEL_DIR, "config.json");

fs.mkdirSync(SERVER_DIR, { recursive: true });
fs.mkdirSync(PLUGINS_DIR, { recursive: true });
fs.mkdirSync(PLUGINS_OLD_BACKUP_DIR, { recursive: true });
fs.mkdirSync(BACKUP_DIR, { recursive: true });
fs.mkdirSync(TUNNEL_DIR, { recursive: true });
fs.mkdirSync(UPLOAD_TMP_DIR, { recursive: true });

// Same-filesystem upload temp dir fixes EXDEV crashes
const upload = multer({ dest: UPLOAD_TMP_DIR });

function safeMoveFile(src, dest) {
  try {
    fs.renameSync(src, dest);
  } catch (err) {
    if (err.code === "EXDEV") {
      fs.copyFileSync(src, dest);
      fs.rmSync(src, { force: true });
    } else {
      throw err;
    }
  }
}

if (!fs.existsSync(CONFIG_FILE)) {
  fs.writeFileSync(CONFIG_FILE, JSON.stringify({
    ram: "6600M",
    javaPath: path.join(BASE_DIR, "java/jdk25/bin/java"),
    mcVersion: "26.3",
    port: 25567,
    playitKey: "",
    minekubeToken: ""
  }, null, 2));
}

let mcProcess = null;
let serverState = "offline";
let playitProcess = null;
let consoleLogs = [];
let tunnelLogs = [];

function getConfig() { return JSON.parse(fs.readFileSync(CONFIG_FILE, "utf8")); }
function saveConfig(cfg) { fs.writeFileSync(CONFIG_FILE, JSON.stringify(cfg, null, 2)); }
function addLog(line) { consoleLogs.push(line); if (consoleLogs.length > 350) consoleLogs.shift(); }
function addTunnelLog(line) { tunnelLogs.push(line); if (tunnelLogs.length > 150) tunnelLogs.shift(); }

function killStrayServerProcesses() {
  try {
    execSync('pkill -9 -f "server.jar nogui" 2>/dev/null || true');
  } catch (e) {}
  [25565, 25566, 25567].forEach(p => {
    try {
      execSync(`fuser -k ${p}/tcp 2>/dev/null || true`);
    } catch (e) {}
  });
}

function detectInstalledVersion() {
  try {
    const jarPath = path.join(SERVER_DIR, "server.jar");
    if (fs.existsSync(jarPath)) {
      const zip = new AdmZip(jarPath);
      const entry = zip.getEntry("version.json");
      if (entry) {
        const vData = JSON.parse(entry.getData().toString("utf8"));
        if (vData.id || vData.name) return String(vData.id || vData.name);
      }
    }
  } catch (e) {}
  return null;
}

function syncVersion(ver) {
  if (!ver) return;
  const cfg = getConfig();
  if (cfg.mcVersion !== ver) { cfg.mcVersion = ver; saveConfig(cfg); }
}

function checkWorldSettingsSafety() {
  try {
    const worldDir = path.join(SERVER_DIR, "world");
    const targetDat = path.join(worldDir, "world_gen_settings.dat");
    if (fs.existsSync(worldDir) && !fs.existsSync(targetDat)) {
      const candidates = [
        path.join(BACKUP_DIR, "world_gen_settings.dat"),
        path.join(SERVER_DIR, "world_nether", "world_gen_settings.dat"),
        path.join(SERVER_DIR, "world_the_end", "world_gen_settings.dat")
      ];
      for (const c of candidates) {
        if (fs.existsSync(c)) {
          fs.copyFileSync(c, targetDat);
          addLog(`[MinxPanel] Restored missing world_gen_settings.dat safely from ${path.basename(path.dirname(c))}`);
          break;
        }
      }
    }
  } catch (e) {}
}

function checkTabJarPresence() {
  try {
    const files = fs.readdirSync(PLUGINS_DIR);
    const hasTabFolder = files.includes("TAB") && fs.statSync(path.join(PLUGINS_DIR, "TAB")).isDirectory();
    const hasTabJar = files.some(f => f.toLowerCase().endsWith(".jar") && /^tab([-_.]|$)/i.test(f));
    if (hasTabFolder && !hasTabJar) {
      addLog("[MinxPanel WARNING] plugins/TAB folder exists, but TAB .jar is missing! Use Plugin Store -> Safe Update Core Plugins to restore.");
    }
  } catch (e) {}
}

// === FIXED: MediaFire & Direct Link Downloader with curl fallback ===
async function downloadFile(url, dest) {
  try {
    const res = await fetch(url, {
      redirect: "follow",
      headers: {
        "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
        "Accept": "*/*"
      }
    });
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const ct = (res.headers.get("content-type") || "").toLowerCase();
    if (ct.includes("text/html") && (url.includes("mediafire.com") || dest.endsWith(".zip") || dest.endsWith(".jar"))) {
      throw new Error("Got HTML page instead of file. Falling back to curl...");
    }
    const buf = Buffer.from(await res.arrayBuffer());
    if (buf.length < 100) throw new Error("Downloaded file is empty or invalid");
    fs.writeFileSync(dest, buf);
  } catch (err) {
    execSync(`curl -fsSL -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" "${url}" -o "${dest}"`);
    if (!fs.existsSync(dest) || fs.statSync(dest).size < 100) {
      throw new Error("Download failed (check if link is public and direct)");
    }
  }
}

async function resolveDirectDownloadUrl(inputUrl) {
  const url = (inputUrl || "").trim();
  if (!url) throw new Error("URL is required");
  if (url.includes("mediafire.com/file/") || url.includes("mediafire.com/download/")) {
    let html = "";
    try {
      const pageRes = await fetch(url, {
        redirect: "follow",
        headers: {
          "User-Agent": "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/126.0.0.0 Safari/537.36",
          "Accept": "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"
        }
      });
      html = await pageRes.text();
    } catch (e) {
      html = execSync(`curl -fsSL -A "Mozilla/5.0 (Windows NT 10.0; Win64; x64)" "${url}"`).toString("utf8");
    }
    const patterns = [
      /href=["'](https?:\/\/download[0-9]*\.mediafire\.com\/[^"']+)["']/i,
      /id=["']downloadButton["'][^>]*href=["']([^"']+)["']/i,
      /aria-label=["']Download file["'][^>]*href=["']([^"']+)["']/i,
      /window\.location\.href\s*=\s*["'](https?:\/\/download[0-9]*\.mediafire\.com\/[^"']+)["']/i
    ];
    for (const re of patterns) {
      const m = html.match(re);
      if (m && m[1]) return m[1].replace(/&amp;/g, "&");
    }
    throw new Error("Could not extract MediaFire direct link. Make sure the file is public.");
  }
  return url;
}

app.get("/", (req, res) => {
  res.setHeader("Content-Type", "text/html; charset=utf-8");
  res.sendFile(path.join(PANEL_DIR, "index.html"));
});

app.get("/api/status", (req, res) => {
  const detected = detectInstalledVersion();
  if (detected) syncVersion(detected);
  res.json({
    online: serverState === "online",
    state: serverState,
    playitRunning: playitProcess !== null,
    config: getConfig(),
    logs: consoleLogs.slice(-140),
    tunnelLogs: tunnelLogs.slice(-80)
  });
});

app.post("/api/power", (req, res) => {
  const { action } = req.body;
  const cfg = getConfig();

  if (action === "start" || action === "restart") {
    const oldProc = mcProcess;
    mcProcess = null;
    serverState = "starting";
    if (oldProc) {
      try { oldProc.removeAllListeners(); oldProc.kill("SIGKILL"); } catch (e) {}
    }

    // Anti-Crash: clean stray Java processes & occupied MC ports before boot
    killStrayServerProcesses();

    if (!fs.existsSync(cfg.javaPath)) {
      addLog(`[ERROR] Java not found at ${cfg.javaPath}`);
      serverState = "offline";
      return res.status(400).json({ error: "Java missing!" });
    }
    if (!fs.existsSync(path.join(SERVER_DIR, "server.jar"))) {
      addLog("[ERROR] server.jar missing!");
      serverState = "offline";
      return res.status(400).json({ error: "server.jar missing!" });
    }

    fs.writeFileSync(path.join(SERVER_DIR, "eula.txt"), "eula=true\n");
    checkWorldSettingsSafety();
    checkTabJarPresence();

    ["world", "world_nether", "world_the_end"].forEach(w => {
      const lockFile = path.join(SERVER_DIR, w, "session.lock");
      try { if (fs.existsSync(lockFile)) fs.rmSync(lockFile, { force: true }); } catch (e) {}
    });

    try {
      fs.readdirSync(SERVER_DIR).forEach(f => {
        if (f.endsWith(".jfr")) fs.rmSync(path.join(SERVER_DIR, f), { force: true });
      });
    } catch (e) {}

    const propFile = path.join(SERVER_DIR, "server.properties");
    if (fs.existsSync(propFile)) {
      try {
        let pText = fs.readFileSync(propFile, "utf8");
        if (/^server-ip=.+/m.test(pText)) {
          pText = pText.replace(/^server-ip=.*/m, "server-ip=");
          fs.writeFileSync(propFile, pText);
        }
      } catch (e) {}
    }

    const cleanRam = String(cfg.ram || "6600M").replace(/[^0-9]/g, "") || "6600";
    addLog(`[MinxPanel] Starting Paper ${cfg.mcVersion} (${cleanRam}M RAM, Anti-Crash Mode)...`);

    const proc = spawn(cfg.javaPath, [
      "-Xms512M",
      `-Xmx${cleanRam}M`,
      "-XX:+UseG1GC",
      "-XX:+ParallelRefProcEnabled",
      "-XX:MaxGCPauseMillis=200",
      "-XX:+UnlockExperimentalVMOptions",
      "-XX:+DisableExplicitGC",
      "-XX:-FlightRecorder",
      "-Dspark.disable=true",
      "-DPaper.IgnoreJavaVersion=true",
      "-jar",
      "server.jar",
      "nogui"
    ], { cwd: SERVER_DIR });
    mcProcess = proc;

    proc.stdout.on("data", d => d.toString().split("\n").filter(Boolean).forEach(line => {
      if (mcProcess !== proc) return;
      const m = line.match(/Starting minecraft server version\s+([0-9a-zA-Z._-]+)/i);
      if (m && m[1]) syncVersion(m[1]);
      if (/Done \([0-9.]+s\)! For help/i.test(line)) serverState = "online";
      addLog(line);
    }));
    proc.stderr.on("data", d => d.toString().split("\n").filter(Boolean).forEach(line => {
      if (mcProcess === proc) addLog(line);
    }));
    proc.on("error", err => {
      if (mcProcess === proc) {
        addLog(`[SPAWN ERROR] ${err.message}`);
        mcProcess = null;
        serverState = "offline";
      }
    });
    proc.on("close", code => {
      if (mcProcess === proc) {
        addLog(`[MinxPanel] Server stopped (code ${code}).`);
        mcProcess = null;
        serverState = "offline";
      }
    });
    return res.json({ ok: true });
  }

  if (action === "stop") {
    if (mcProcess) {
      const targetProc = mcProcess;
      try { targetProc.stdin.write("stop\n"); } catch (e) {}
      setTimeout(() => {
        if (mcProcess === targetProc) {
          try { targetProc.kill("SIGKILL"); } catch (e) {}
          mcProcess = null;
          serverState = "offline";
        }
      }, 6000);
    } else {
      serverState = "offline";
    }
    return res.json({ ok: true });
  }

  if (action === "kill") {
    if (mcProcess) {
      const targetProc = mcProcess;
      mcProcess = null;
      try { targetProc.removeAllListeners(); targetProc.kill("SIGKILL"); } catch (e) {}
    }
    killStrayServerProcesses();
    serverState = "offline";
    return res.json({ ok: true });
  }
});

app.post("/api/command", (req, res) => {
  if (!mcProcess) return res.status(400).json({ error: "Server is offline" });
  mcProcess.stdin.write(req.body.cmd + "\n");
  addLog(`> ${req.body.cmd}`);
  res.json({ ok: true });
});

app.post("/api/settings", (req, res) => {
  const cfg = getConfig();
  if (req.body.ram) cfg.ram = req.body.ram;
  saveConfig(cfg);
  res.json({ ok: true });
});

app.post("/api/playit", async (req, res) => {
  const { action, secretKey } = req.body;
  const cfg = getConfig();
  if (secretKey !== undefined) { cfg.playitKey = secretKey; saveConfig(cfg); }
  if (action === "stop") {
    if (playitProcess) { playitProcess.kill("SIGKILL"); playitProcess = null; }
    addTunnelLog("[Playit.gg] Stopped.");
    return res.json({ ok: true });
  }
  try {
    const binPath = path.join(TUNNEL_DIR, "playit");
    if (!fs.existsSync(binPath)) {
      addTunnelLog("[Playit.gg] Downloading agent...");
      await downloadFile("https://github.com/playit-cloud/playit-agent/releases/latest/download/playit-linux-amd64", binPath);
      fs.chmodSync(binPath, 0o755);
    }
    if (playitProcess) playitProcess.kill("SIGKILL");
    playitProcess = spawn(binPath, cfg.playitKey ? ["--secret", cfg.playitKey] : [], { cwd: TUNNEL_DIR });
    playitProcess.stdout.on("data", d => d.toString().split("\n").filter(Boolean).forEach(l => addTunnelLog("[Playit] " + l)));
    playitProcess.stderr.on("data", d => d.toString().split("\n").filter(Boolean).forEach(l => addTunnelLog("[Playit] " + l)));
    playitProcess.on("close", () => { playitProcess = null; });
    addTunnelLog("[Playit.gg] Tunnel started!");
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/minekube/auto-install", async (req, res) => {
  fs.mkdirSync(PLUGINS_DIR, { recursive: true });
  const destJar = path.join(PLUGINS_DIR, "connect-spigot.jar");

  try {
    const gr = await fetch("https://api.github.com/repos/minekube/connect-java/releases/latest", { headers: { "User-Agent": "MinxPanel/5.9" } });
    if (gr.ok) {
      const gData = await gr.json();
      const assets = gData.assets || [];
      const asset = assets.find(a => a.name.toLowerCase().includes("spigot") && a.name.endsWith(".jar")) ||
                    assets.find(a => a.name.toLowerCase().includes("paper") && a.name.endsWith(".jar")) ||
                    assets.find(a => a.name.toLowerCase().includes("bukkit") && a.name.endsWith(".jar"));
      if (asset && asset.browser_download_url) {
        await downloadFile(asset.browser_download_url, destJar);
        addTunnelLog(`[MineKube] Installed connect-spigot.jar (${asset.name})! Restart server.`);
        return res.json({ ok: true, filename: "connect-spigot.jar" });
      }
    }
  } catch (e) {}

  for (const slug of ["connect", "minekube-connect"]) {
    try {
      const r = await fetch(`https://api.modrinth.com/v2/project/${slug}/version`, { headers: { "User-Agent": "MinxPanel/5.9" } });
      if (r.ok) {
        const versions = await r.json();
        if (Array.isArray(versions) && versions.length > 0) {
          const jarVer = versions.find(v =>
            (v.loaders || []).some(l => ["paper", "spigot", "bukkit", "purpur"].includes(l.toLowerCase()))
          );
          if (jarVer) {
            const file = (jarVer.files || []).find(f => f.filename.toLowerCase().includes("spigot") && f.filename.endsWith(".jar")) ||
                         (jarVer.files || []).find(f => f.filename.endsWith(".jar"));
            if (file && file.url) {
              await downloadFile(file.url, destJar);
              addTunnelLog(`[MineKube] Installed connect-spigot.jar via Modrinth! Restart server.`);
              return res.json({ ok: true, filename: "connect-spigot.jar" });
            }
          }
        }
      }
    } catch (e) {}
  }

  res.status(400).json({ error: "connect-spigot.jar could not be fetched automatically." });
});

app.post("/api/minekube/save-config", (req, res) => {
  try {
    const { endpoint, token } = req.body;
    const mkDir = path.join(SERVER_DIR, "plugins", "MinekubeConnect");
    fs.mkdirSync(mkDir, { recursive: true });
    let yml = "# Configured by MinxPanel\n";
    if (endpoint && endpoint.trim()) yml += `endpoint: "${endpoint.trim()}"\n`;
    if (token && token.trim()) yml += `token: "${token.trim()}"\n`;
    yml += "enabled: true\n";
    fs.writeFileSync(path.join(mkDir, "config.yml"), yml);
    addTunnelLog("[MineKube] Endpoint & Token saved to config.yml! Restart server.");
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.get("/api/files", (req, res) => {
  const target = path.join(SERVER_DIR, req.query.path || "");
  if (!fs.existsSync(target)) return res.json([]);
  const items = fs.readdirSync(target).map(name => ({
    name,
    isDir: fs.statSync(path.join(target, name)).isDirectory()
  }));
  items.sort((a, b) => (b.isDir - a.isDir) || a.name.localeCompare(b.name));
  res.json(items);
});
app.get("/api/files/read", (req, res) => res.json({ content: fs.readFileSync(path.join(SERVER_DIR, req.query.path || ""), "utf8") }));
app.post("/api/files/save", (req, res) => { fs.writeFileSync(path.join(SERVER_DIR, req.body.path), req.body.content); res.json({ ok: true }); });
app.post("/api/files/mkdir", (req, res) => { fs.mkdirSync(path.join(SERVER_DIR, req.body.path), { recursive: true }); res.json({ ok: true }); });
app.post("/api/files/rename", (req, res) => {
  const oldP = path.join(SERVER_DIR, req.body.oldPath);
  fs.renameSync(oldP, path.join(path.dirname(oldP), req.body.newName));
  res.json({ ok: true });
});
app.post("/api/files/zip", (req, res) => {
  try {
    const paths = req.body.paths || [];
    const curDir = req.body.currentDir || "";
    const zip = new AdmZip();
    paths.forEach(p => {
      const full = path.join(SERVER_DIR, p);
      if (fs.existsSync(full)) {
        if (fs.statSync(full).isDirectory()) zip.addLocalFolder(full, path.basename(full));
        else zip.addLocalFile(full);
      }
    });
    const zipName = paths.length === 1 ? path.basename(paths[0]) + ".zip" : `archive-${Date.now()}.zip`;
    zip.writeZip(path.join(SERVER_DIR, curDir, zipName));
    res.json({ ok: true, zipName });
  } catch (e) { res.status(400).json({ error: e.message }); }
});
app.post("/api/files/extract", (req, res) => {
  try {
    const zipPath = path.join(SERVER_DIR, req.body.path);
    new AdmZip(zipPath).extractAllTo(path.dirname(zipPath), true);
    res.json({ ok: true });
  } catch (e) { res.status(400).json({ error: e.message }); }
});
app.get("/api/files/download", (req, res) => {
  const target = path.join(SERVER_DIR, req.query.path || "");
  if (fs.existsSync(target) && !fs.statSync(target).isDirectory()) return res.download(target);
  res.status(404).send("Not found");
});
app.post("/api/files/upload", upload.single("file"), (req, res) => {
  try {
    if (!req.file) return res.status(400).json({ error: "No file uploaded" });
    const destDir = path.join(SERVER_DIR, req.body.path || "");
    fs.mkdirSync(destDir, { recursive: true });
    safeMoveFile(req.file.path, path.join(destDir, req.file.originalname));
    res.json({ ok: true, filename: req.file.originalname });
  } catch (e) {
    res.status(400).json({ error: e.message });
  }
});
app.post("/api/files/import-url", async (req, res) => {
  try {
    const directUrl = await resolveDirectDownloadUrl(req.body.url);
    const destDir = path.join(SERVER_DIR, req.body.path || "");
    fs.mkdirSync(destDir, { recursive: true });
    const rawName = decodeURIComponent(directUrl.split("?")[0].split("/").pop() || `file-${Date.now()}`);
    const fileName = rawName.replace(/[^a-zA-Z0-9._-]/g, "_") || `file-${Date.now()}`;
    await downloadFile(directUrl, path.join(destDir, fileName));
    res.json({ ok: true, filename: fileName });
  } catch (e) { res.status(400).json({ error: e.message }); }
});
app.post("/api/files/delete", (req, res) => {
  const paths = req.body.paths || (req.body.path ? [req.body.path] : []);
  paths.forEach(p => fs.rmSync(path.join(SERVER_DIR, p), { recursive: true, force: true }));
  res.json({ ok: true });
});

app.post("/api/plugins/search", async (req, res) => {
  try {
    const q = (req.body.query || "").trim();
    const source = req.body.source || "all";
    const page = Math.max(1, parseInt(req.body.page) || 1);
    const limit = source === "all" ? 5 : 8;
    const offset = (page - 1) * limit;
    const srvVer = String(getConfig().mcVersion || "26.3");
    let results = [];

    if (source === "all" || source === "modrinth") {
      try {
        const mUrl = q
          ? `https://api.modrinth.com/v2/search?query=${encodeURIComponent(q)}&facets=[["project_type:plugin"]]&limit=${limit}&offset=${offset}`
          : `https://api.modrinth.com/v2/search?facets=[["project_type:plugin"]]&index=downloads&limit=${limit}&offset=${offset}`;
        const mr = await (await fetch(mUrl, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
        (mr.hits || []).forEach(h => {
          const vers = h.versions || [];
          results.push({
            id: h.project_id,
            source: "modrinth",
            title: h.title,
            description: h.description || "Modrinth Plugin",
            icon: h.icon_url || "https://cdn.modrinth.com/assets/unknown_server.png",
            downloads: h.downloads || 0,
            versions: vers,
            compatible: vers.includes(srvVer) || vers.some(v => v.startsWith(srvVer.split(".")[0] + "."))
          });
        });
      } catch (e) {}
    }

    if (source === "all" || source === "spigot") {
      try {
        const sUrl = q
          ? `https://api.spiget.org/v2/search/resources/${encodeURIComponent(q)}?size=${limit}&page=${page}`
          : `https://api.spiget.org/v2/resources/free?size=${limit}&page=${page}&sort=-downloads`;
        const sr = await (await fetch(sUrl, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
        if (Array.isArray(sr)) {
          sr.forEach(s => {
            const vers = s.testedVersions || [];
            results.push({
              id: String(s.id),
              source: "spigot",
              title: s.name,
              description: s.tag || "SpigotMC Plugin",
              icon: (s.icon && s.icon.url) ? `https://www.spigotmc.org/${s.icon.url}` : "https://static.spigotmc.org/styles/spigot/xenforo/avatars/avatar_s.png",
              downloads: s.downloads || 0,
              versions: vers,
              compatible: vers.includes(srvVer) || vers.some(v => srvVer.startsWith(v))
            });
          });
        }
      } catch (e) {}
    }
    res.json({ hits: results, page, srvVer });
  } catch (e) { res.json({ hits: [], page: 1, srvVer: "26.3" }); }
});

app.get("/api/plugins/details", async (req, res) => {
  try {
    const { source, id } = req.query;
    if (source === "modrinth") {
      const p = await (await fetch(`https://api.modrinth.com/v2/project/${id}`, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
      return res.json({
        title: p.title,
        body: p.body || p.description || "",
        icon: p.icon_url || "https://cdn.modrinth.com/assets/unknown_server.png",
        downloads: p.downloads || 0,
        versions: p.game_versions || [],
        source: "Modrinth"
      });
    } else {
      const s = await (await fetch(`https://api.spiget.org/v2/resources/${id}`, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
      let body = s.tag || "";
      if (s.description) {
        try { body = Buffer.from(s.description, "base64").toString("utf8").replace(/<[^>]*>?/gm, " "); } catch (e) {}
      }
      return res.json({
        title: s.name,
        body: body.slice(0, 3500),
        icon: (s.icon && s.icon.url) ? `https://www.spigotmc.org/${s.icon.url}` : "https://static.spigotmc.org/styles/spigot/xenforo/avatars/avatar_s.png",
        downloads: s.downloads || 0,
        versions: s.testedVersions || [],
        source: "SpigotMC"
      });
    }
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.get("/api/plugins/versions", async (req, res) => {
  try {
    const { source, id } = req.query;
    const srvVer = String(getConfig().mcVersion || "26.3");
    if (source === "modrinth") {
      const list = await (await fetch(`https://api.modrinth.com/v2/project/${id}/version`, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
      return res.json({
        srvVer,
        versions: (list || []).slice(0, 25).map(v => {
          const file = v.files.find(f => f.filename.endsWith(".jar")) || v.files[0];
          const gVers = v.game_versions || [];
          return {
            name: v.name || v.version_number,
            gameVersions: gVers,
            compatible: gVers.includes(srvVer) || gVers.some(g => g.startsWith(srvVer.split(".")[0] + ".")),
            downloadUrl: file ? file.url : "",
            filename: file ? file.filename : `${id}.jar`
          };
        })
      });
    } else {
      const list = await (await fetch(`https://api.spiget.org/v2/resources/${id}/versions?size=20&sort=-id`, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
      const info = await (await fetch(`https://api.spiget.org/v2/resources/${id}`, { headers: { "User-Agent": "MinxPanel/5.9" } })).json();
      const tested = info.testedVersions || [];
      return res.json({
        srvVer,
        versions: (Array.isArray(list) ? list : []).map(v => ({
          name: v.name || `Version ${v.id}`,
          gameVersions: tested,
          compatible: tested.includes(srvVer) || tested.some(x => srvVer.startsWith(x)),
          downloadUrl: `https://api.spiget.org/v2/resources/${id}/versions/${v.id}/download`,
          filename: `${(info.name || id).replace(/[^a-zA-Z0-9_-]/g, "")}-${v.id}.jar`
        }))
      });
    }
  } catch (e) { res.status(400).json({ error: e.message }); }
});

app.post("/api/plugins/install", async (req, res) => {
  try {
    const { downloadUrl, filename } = req.body;
    fs.mkdirSync(PLUGINS_DIR, { recursive: true });
    await downloadFile(downloadUrl, path.join(PLUGINS_DIR, filename));
    res.json({ ok: true, filename });
  } catch (e) { res.status(400).json({ error: "External link or download failed: " + e.message }); }
});

app.get("/api/plugins/list", (req, res) => {
  try {
    fs.mkdirSync(PLUGINS_DIR, { recursive: true });
    const list = fs.readdirSync(PLUGINS_DIR)
      .filter(f => f.toLowerCase().endsWith(".jar"))
      .map(name => ({
        name,
        sizeKB: (fs.statSync(path.join(PLUGINS_DIR, name)).size / 1024).toFixed(1)
      }))
      .sort((a, b) => a.name.localeCompare(b.name));
    res.json({ ok: true, plugins: list });
  } catch (e) {
    res.status(400).json({ error: e.message });
  }
});

// Safe Auto-Update All Core Plugins (preserves config.yml & worlds; moves old jars to plugins_old_backup)
app.post("/api/plugins/update-all", async (req, res) => {
  try {
    fs.mkdirSync(PLUGINS_DIR, { recursive: true });
    fs.mkdirSync(PLUGINS_OLD_BACKUP_DIR, { recursive: true });
    addLog("[MinxPanel] Starting safe plugin updater (configs preserved)...");

    const modrinthTargets = [
      { name: "ViaVersion", slug: "viaversion", match: /^viaversion/i },
      { name: "ViaBackwards", slug: "viabackwards", match: /^viabackwards/i },
      { name: "TAB", slug: "tab-was-taken", match: /^tab[-_.]/i },
      { name: "PlayerKits2", slug: "playerkits-2", match: /playerkits/i },
      { name: "AxAFKZone", slug: "axafkzone", match: /axafkzone/i },
      { name: "FastAsyncWorldEdit", slug: "fastasyncworldedit", match: /fastasyncworldedit|fawe/i },
      { name: "AxPlayerWarps", slug: "axplayerwarps", match: /axplayerwarps/i },
      { name: "AxTrade", slug: "axtrade", match: /axtrade/i }
    ];

    const spigetTargets = [
      { name: "BetterRTP", id: "36081", match: /betterrtp/i, filename: "BetterRTP-latest.jar" },
      { name: "DailyRewards", id: "84942", match: /dailyrewards|daily-rewards/i, filename: "DailyRewards-latest.jar" }
    ];

    const files = fs.readdirSync(PLUGINS_DIR).filter(f => f.endsWith(".jar"));
    const results = [];

    for (const t of modrinthTargets) {
      try {
        const r = await fetch(`https://api.modrinth.com/v2/project/${t.slug}/version`, { headers: { "User-Agent": "MinxPanel-Updater/5.9" } });
        if (!r.ok) { results.push(`⚠️ ${t.name}: skipped`); continue; }
        const versions = await r.json();
        const latest = versions.find(v => (v.loaders || []).some(l => ["paper", "spigot", "bukkit", "purpur"].includes(l.toLowerCase())) && (v.files || []).some(f => f.filename.endsWith(".jar")));
        if (!latest) { results.push(`⚠️ ${t.name}: no compatible jar`); continue; }
        const fileObj = latest.files.find(f => f.filename.endsWith(".jar"));
        files.filter(f => t.match.test(f)).forEach(oldJar => {
          fs.renameSync(path.join(PLUGINS_DIR, oldJar), path.join(PLUGINS_OLD_BACKUP_DIR, oldJar));
        });
        await downloadFile(fileObj.url, path.join(PLUGINS_DIR, fileObj.filename));
        const msg = `✅ Updated: ${t.name} -> ${fileObj.filename}`;
        addLog(msg); results.push(msg);
      } catch (e) { results.push(`❌ ${t.name}: ${e.message}`); }
    }

    for (const t of spigetTargets) {
      try {
        const dl = await fetch(`https://api.spiget.org/v2/resources/${t.id}/download`, { redirect: "follow", headers: { "User-Agent": "MinxPanel-Updater/5.9" } });
        if (!dl.ok) { results.push(`⚠️ ${t.name}: HTTP ${dl.status}`); continue; }
        const buf = Buffer.from(await dl.arrayBuffer());
        if (buf.length < 10000) { results.push(`⚠️ ${t.name}: external link`); continue; }
        files.filter(f => t.match.test(f)).forEach(oldJar => {
          fs.renameSync(path.join(PLUGINS_DIR, oldJar), path.join(PLUGINS_OLD_BACKUP_DIR, oldJar));
        });
        fs.writeFileSync(path.join(PLUGINS_DIR, t.filename), buf);
        const msg = `✅ Updated (Spigot): ${t.name} -> ${t.filename}`;
        addLog(msg); results.push(msg);
      } catch (e) { results.push(`❌ ${t.name}: ${e.message}`); }
    }

    addLog("[MinxPanel] Safe plugin update complete! Restart server to apply.");
    res.json({ ok: true, results });
  } catch (e) {
    res.status(400).json({ error: e.message });
  }
});

const FALLBACK_PAPER_VERSIONS = [
  "26.3","26.2","26.1.2","26.1.1","26.1",
  "1.21.11","1.21.10","1.21.8","1.21.7","1.21.6","1.21.5","1.21.4","1.21.3","1.21.1","1.21",
  "1.20.6","1.20.4","1.20.2","1.20.1","1.19.4","1.19.2","1.18.2","1.17.1","1.16.5","1.12.2","1.8.8"
];

async function fetchPaperVersionsList() {
  try {
    const r = await fetch("https://api.papermc.io/v2/projects/paper", { headers: { "User-Agent": "MinxPanel/5.9" } });
    if (r.ok) {
      const data = await r.json();
      if (Array.isArray(data.versions) && data.versions.length > 0) {
        return Array.from(new Set([...data.versions.slice().reverse(), ...FALLBACK_PAPER_VERSIONS]));
      }
    }
  } catch (e) {}
  return FALLBACK_PAPER_VERSIONS;
}

async function fetchPaperBuildsList(ver) {
  try {
    const r = await fetch(`https://api.papermc.io/v2/projects/paper/versions/${encodeURIComponent(ver)}`, { headers: { "User-Agent": "MinxPanel/5.9" } });
    if (r.ok) {
      const data = await r.json();
      if (Array.isArray(data.builds) && data.builds.length > 0) {
        return data.builds.map(b => (typeof b === "object" ? b.build : b)).reverse();
      }
    }
  } catch (e) {}
  try {
    const r3 = await fetch(`https://fill.papermc.io/v3/projects/paper/versions/${encodeURIComponent(ver)}/builds`, { headers: { "User-Agent": "MinxPanel/5.9" } });
    if (r3.ok) {
      const d3 = await r3.json();
      const arr = Array.isArray(d3) ? d3 : (d3.builds || []);
      if (arr.length > 0) return arr.map(b => b.id || b.build).reverse();
    }
  } catch (e) {}
  return [];
}

app.get("/api/paper/versions", async (req, res) => {
  const current = getConfig().mcVersion || "26.3";
  const versions = await fetchPaperVersionsList();
  res.json({ versions, current });
});

app.get("/api/paper/builds/:ver", async (req, res) => {
  const builds = await fetchPaperBuildsList(req.params.ver);
  res.json({ builds: builds.length ? builds : ["latest"] });
});

app.post("/api/version/install", async (req, res) => {
  try {
    const ver = (req.body.version || "26.3").trim();
    let build = req.body.build || "latest";
    if (build === "latest") {
      const builds = await fetchPaperBuildsList(ver);
      if (!builds.length) return res.status(400).json({ error: `No builds found for PaperMC ${ver}` });
      build = builds[0];
    }
    const jarDest = path.join(SERVER_DIR, "server.jar");
    const v2Url = `https://api.papermc.io/v2/projects/paper/versions/${encodeURIComponent(ver)}/builds/${build}/downloads/paper-${ver}-${build}.jar`;
    try {
      await downloadFile(v2Url, jarDest);
    } catch (errV2) {
      const r3 = await fetch(`https://fill.papermc.io/v3/projects/paper/versions/${encodeURIComponent(ver)}/builds/${build}`, { headers: { "User-Agent": "MinxPanel/5.9" } });
      if (!r3.ok) throw new Error(`Download failed for Paper ${ver} Build #${build}`);
      const d3 = await r3.json();
      const dlUrl = d3?.downloads?.["server:default"]?.url || d3?.downloads?.application?.url;
      if (!dlUrl) throw new Error("JAR download URL not found");
      await downloadFile(dlUrl, jarDest);
    }
    if (fs.statSync(jarDest).size < 1000000) throw new Error("Downloaded server.jar is incomplete");
    const cfg = getConfig(); cfg.mcVersion = ver; saveConfig(cfg);
    addLog(`[MinxPanel] Installed PaperMC ${ver} (Build #${build}) successfully!`);
    res.json({ ok: true, version: ver, build });
  } catch (e) { res.status(400).json({ error: e.message }); }
});

function smartExtractBackup(zipPath) {
  const zip = new AdmZip(zipPath);
  const entries = zip.getEntries();
  if (!entries.length) throw new Error("ZIP file is empty");

  const topLevels = new Set(entries.map(e => e.entryName.split("/")[0]).filter(Boolean));
  const hasWrapper = topLevels.size === 1 && !["world", "plugins", "config", "logs"].includes([...topLevels][0]);
  const prefix = hasWrapper ? [...topLevels][0] + "/" : "";

  let pluginCount = 0;
  entries.forEach(entry => {
    if (entry.isDirectory) return;
    let relPath = entry.entryName;
    if (prefix && relPath.startsWith(prefix)) relPath = relPath.slice(prefix.length);
    if (!relPath || relPath === "server.jar" || relPath === "eula.txt") return;

    const destPath = path.join(SERVER_DIR, relPath);
    fs.mkdirSync(path.dirname(destPath), { recursive: true });
    fs.writeFileSync(destPath, entry.getData());
    if (relPath.startsWith("plugins/") && relPath.endsWith(".jar")) pluginCount++;
  });

  const sbExists = fs.existsSync(path.join(SERVER_DIR, "world", "data", "scoreboard.dat"));
  addLog(`[Backup] Extracted safely! Plugins in zip: ${pluginCount} | scoreboard.dat: ${sbExists ? "OK" : "Missing"}`);
  return { pluginCount, sbExists };
}

app.get("/api/backups", (req, res) => {
  const list = fs.readdirSync(BACKUP_DIR).filter(f => f.endsWith(".zip")).map(name => ({
    name, sizeMB: (fs.statSync(path.join(BACKUP_DIR, name)).size / (1024 * 1024)).toFixed(2)
  }));
  res.json(list);
});
app.post("/api/backups/create", (req, res) => {
  const zip = new AdmZip(); zip.addLocalFolder(SERVER_DIR);
  const name = `backup-${Date.now()}.zip`; zip.writeZip(path.join(BACKUP_DIR, name));
  res.json({ ok: true, name });
});
app.post("/api/backups/import-url", async (req, res) => {
  try {
    const directUrl = await resolveDirectDownloadUrl(req.body.url);
    const autoRestore = !!req.body.autoRestore;
    const name = `imported-${Date.now()}.zip`;
    const dest = path.join(BACKUP_DIR, name);
    await downloadFile(directUrl, dest);
    let info = null;
    if (autoRestore) info = smartExtractBackup(dest);
    res.json({ ok: true, name, restored: autoRestore, info });
  } catch (e) { res.status(400).json({ error: "Download failed: " + e.message }); }
});
app.post("/api/backups/upload", upload.single("file"), (req, res) => {
  try {
    if (!req.file) return res.status(400).json({ error: "No file uploaded" });
    const name = req.file.originalname.endsWith(".zip") ? req.file.originalname : req.file.originalname + ".zip";
    safeMoveFile(req.file.path, path.join(BACKUP_DIR, name));
    res.json({ ok: true, name });
  } catch (e) {
    res.status(400).json({ error: e.message });
  }
});
app.get("/api/backups/download", (req, res) => {
  const target = path.join(BACKUP_DIR, req.query.name || "");
  if (fs.existsSync(target)) return res.download(target);
  res.status(404).send("Not found");
});
app.post("/api/backups/restore", (req, res) => {
  try {
    const info = smartExtractBackup(path.join(BACKUP_DIR, req.body.name));
    res.json({ ok: true, info });
  } catch (e) { res.status(400).json({ error: e.message }); }
});
app.post("/api/backups/delete", (req, res) => {
  fs.rmSync(path.join(BACKUP_DIR, req.body.name), { force: true });
  res.json({ ok: true });
});

app.get("/api/properties", (req, res) => {
  const propPath = path.join(SERVER_DIR, "server.properties");
  if (!fs.existsSync(propPath)) return res.json({ exists: false, props: {} });
  const props = {};
  fs.readFileSync(propPath, "utf8").split("\n").forEach(l => {
    if (l && !l.startsWith("#") && l.includes("=")) {
      const idx = l.indexOf("=");
      props[l.slice(0, idx).trim()] = l.slice(idx + 1).trim();
    }
  });
  res.json({ exists: true, props });
});
app.post("/api/properties", (req, res) => {
  const propPath = path.join(SERVER_DIR, "server.properties");
  const updates = req.body.props || {};
  let lines = fs.existsSync(propPath) ? fs.readFileSync(propPath, "utf8").split("\n") : [];
  const handled = new Set();
  lines = lines.map(l => {
    if (l && !l.startsWith("#") && l.includes("=")) {
      const key = l.slice(0, l.indexOf("=")).trim();
      if (updates[key] !== undefined) { handled.add(key); return `${key}=${updates[key]}`; }
    }
    return l;
  });
  Object.keys(updates).forEach(k => { if (!handled.has(k)) lines.push(`${k}=${updates[k]}`); });
  fs.writeFileSync(propPath, lines.join("\n"));
  res.json({ ok: true });
});

app.listen(8080, "0.0.0.0", () => console.log("MinxPanel Mobile Pro v5.9 Anti-Crash running on 8080"));
EOF_SRV

node -c "$BASE_DIR/panel/server.js"

# 6. Write Ultra-Premium UTF-8 UI (index.html)
echo "[5/6] Writing Ultra-Premium UTF-8 UI..."
cat << 'EOF_HTML' > "$BASE_DIR/panel/index.html"
<!DOCTYPE html>
<html lang="en">
<head>
<meta charset="UTF-8">
<meta name="viewport" content="width=device-width, initial-scale=1.0, maximum-scale=1.0, user-scalable=no">
<title>MinxPanel Mobile Pro</title>
<style>
  :root {
    --bg:#060913; --card:rgba(17,24,39,0.86); --border:rgba(59,130,246,0.18);
    --accent:#3b82f6; --accent2:#6366f1; --green:#10b981; --red:#ef4444;
    --text:#f8fafc; --muted:#94a3b8;
  }
  * { box-sizing:border-box; margin:0; padding:0; font-family:-apple-system,BlinkMacSystemFont,"Segoe UI",Roboto,sans-serif; }
  body {
    background: radial-gradient(circle at top right, rgba(59,130,246,0.15), transparent 45%),
                radial-gradient(circle at bottom left, rgba(16,185,129,0.1), transparent 45%),
                var(--bg);
    color:var(--text); min-height:100vh; padding-bottom:28px;
  }
  header {
    position:sticky; top:0; z-index:20;
    background:rgba(10,14,26,0.88); backdrop-filter:blur(14px);
    border-bottom:1px solid var(--border); padding:12px 16px;
    display:flex; justify-content:space-between; align-items:center;
    box-shadow:0 4px 20px rgba(0,0,0,0.4);
  }
  .brand { font-weight:800; font-size:1.08rem; display:flex; align-items:center; gap:10px; letter-spacing:0.2px; }
  .menu-btn {
    background:linear-gradient(135deg,#1e293b,#0f172a); border:1px solid var(--border);
    color:#fff; border-radius:10px; padding:7px 12px; font-size:1.15rem; cursor:pointer; line-height:1;
    box-shadow:0 2px 10px rgba(0,0,0,0.3);
  }
  .badge { font-size:0.7rem; padding:3px 10px; border-radius:99px; font-weight:800; letter-spacing:0.4px; }
  .online { background:rgba(16,185,129,0.18); color:#34d399; border:1px solid rgba(16,185,129,0.4); box-shadow:0 0 12px rgba(16,185,129,0.25); }
  .starting { background:rgba(245,158,11,0.2); color:#fbbf24; border:1px solid rgba(245,158,11,0.45); box-shadow:0 0 12px rgba(245,158,11,0.25); }
  .offline { background:rgba(239,68,68,0.18); color:#f87171; border:1px solid rgba(239,68,68,0.35); }
  .drawer-backdrop { display:none; position:fixed; inset:0; background:rgba(3,6,14,0.8); backdrop-filter:blur(5px); z-index:40; }
  .drawer-backdrop.open { display:block; }
  .left-drawer {
    position:fixed; top:0; left:-280px; bottom:0; width:268px;
    background:linear-gradient(180deg,#0f172a 0%,#090e1c 100%);
    border-right:1px solid var(--border); z-index:45;
    transition:left 0.24s cubic-bezier(.4,0,.2,1);
    display:flex; flex-direction:column; padding:18px 14px; overflow-y:auto;
    box-shadow:10px 0 35px rgba(0,0,0,0.6);
  }
  .left-drawer.open { left:0; }
  .drawer-head { display:flex; justify-content:space-between; align-items:center; padding-bottom:14px; margin-bottom:12px; border-bottom:1px solid var(--border); font-weight:900; font-size:1.05rem; }
  .drawer-item {
    width:100%; background:transparent; border:1px solid transparent; border-radius:12px;
    color:var(--muted); display:flex; align-items:center; gap:12px; font-size:0.92rem;
    font-weight:700; padding:12px 13px; cursor:pointer; text-align:left; margin-bottom:6px; transition:all 0.16s ease;
  }
  .drawer-item:hover { background:rgba(59,130,246,0.1); color:#fff; }
  .drawer-item.active {
    background:linear-gradient(135deg,var(--accent),var(--accent2));
    color:#fff; border-color:rgba(96,165,250,0.5); box-shadow:0 4px 16px rgba(59,130,246,0.35);
  }
  main { padding:14px; max-width:680px; margin:auto; }
  .tab { display:none; animation:fadeIn 0.2s ease; }
  .tab.active { display:block; }
  @keyframes fadeIn { from { opacity:0; transform:translateY(6px); } to { opacity:1; transform:translateY(0); } }
  .card {
    background:var(--card); backdrop-filter:blur(12px);
    border:1px solid var(--border); border-radius:16px; padding:15px; margin-bottom:14px;
    box-shadow:0 8px 28px rgba(0,0,0,0.35);
  }
  .card h3 { font-size:0.98rem; margin-bottom:10px; color:#fff; font-weight:800; }
  .power-grid { display:grid; grid-template-columns:repeat(4,1fr); gap:8px; margin-bottom:14px; }
  .btn {
    border:none; border-radius:11px; padding:10px 13px; font-weight:800; font-size:0.82rem;
    cursor:pointer; color:#fff; background:linear-gradient(135deg,var(--accent),#2563eb);
    transition:all 0.15s ease; box-shadow:0 4px 12px rgba(59,130,246,0.28);
  }
  .btn:active { transform:scale(0.95); }
  .btn:disabled { opacity:0.45; }
  .btn-green { background:linear-gradient(135deg,#10b981,#059669); box-shadow:0 4px 14px rgba(16,185,129,0.3); }
  .btn-red { background:linear-gradient(135deg,#ef4444,#dc2626); box-shadow:0 4px 14px rgba(239,68,68,0.28); }
  .btn-dark { background:#1e293b; border:1px solid rgba(148,163,184,0.22); box-shadow:none; }
  .console-box {
    background:#04070f; border:1px solid var(--border); border-radius:12px;
    padding:12px; height:340px; overflow-y:auto; font-family:"JetBrains Mono",monospace;
    font-size:0.76rem; line-height:1.5; color:#cbd5e1; white-space:pre-wrap; word-break:break-word;
  }
  .input-row { display:flex; gap:8px; margin-top:9px; }
  input, select {
    flex:1; background:#090d1a; border:1px solid var(--border); border-radius:11px;
    padding:11px 12px; color:#fff; font-size:0.86rem; outline:none; transition:border 0.15s;
  }
  input:focus, select:focus { border-color:var(--accent); }
  .list-item { display:flex; justify-content:space-between; align-items:center; padding:11px 8px; border-bottom:1px solid rgba(148,163,184,0.12); font-size:0.85rem; }
  .list-item:last-child { border-bottom:none; }
  .paper-hero {
    background:linear-gradient(135deg, rgba(59,130,246,0.28), rgba(16,185,129,0.18));
    border:1px solid rgba(96,165,250,0.45); border-radius:16px; padding:16px; margin-bottom:14px;
    display:flex; justify-content:space-between; align-items:center;
    box-shadow:0 8px 24px rgba(59,130,246,0.15);
  }
  .progress-wrap { width:100%; background:#090d1a; border:1px solid var(--border); border-radius:99px; height:10px; overflow:hidden; margin-top:8px; display:none; }
  .progress-bar { height:100%; width:0%; background:linear-gradient(90deg,var(--accent),var(--green)); transition:width 0.15s; }
  .props-grid { display:grid; grid-template-columns:repeat(auto-fill, minmax(152px, 1fr)); gap:10px; }
  .prop-box {
    background:#090e1c; border:1px solid var(--border); border-radius:13px; padding:12px;
    display:flex; flex-direction:column; justify-content:space-between; gap:10px;
  }
  .prop-box-wide { grid-column: 1 / -1; }
  .prop-title { font-size:0.82rem; font-weight:800; color:#fff; }
  .prop-key { font-size:0.68rem; color:var(--muted); font-family:monospace; margin-top:2px; }
  .switch { position:relative; display:inline-block; width:46px; height:26px; }
  .switch input { opacity:0; width:0; height:0; }
  .slider { position:absolute; cursor:pointer; inset:0; background:#1e293b; border:1px solid var(--border); transition:.2s; border-radius:26px; }
  .slider:before { position:absolute; content:""; height:18px; width:18px; left:3px; bottom:3px; background:#94a3b8; transition:.2s; border-radius:50%; }
  input:checked + .slider { background:var(--green); border-color:var(--green); }
  input:checked + .slider:before { transform:translateX(20px); background:#fff; }
</style>
</head>
<body>

<header>
  <div class="brand">
    <button class="menu-btn" onclick="toggleDrawer()">☰</button>
    <span>⚡ MinxPanel</span>
    <span id="statusBadge" class="badge offline">OFFLINE</span>
  </div>
  <div style="font-size:0.82rem;font-weight:900;color:#93c5fd;background:rgba(59,130,246,0.14);padding:4px 10px;border-radius:8px;border:1px solid rgba(59,130,246,0.3)" id="verLabel">26.3</div>
</header>

<div id="drawerBackdrop" class="drawer-backdrop" onclick="toggleDrawer(false)"></div>
<aside id="leftDrawer" class="left-drawer">
  <div class="drawer-head">
    <span>⚡ MinxPanel Pro</span>
    <button class="btn btn-dark" style="padding:4px 9px" onclick="toggleDrawer(false)">✕</button>
  </div>
  <button class="drawer-item active" onclick="switchTab('console',this)"><span>💻</span>Console</button>
  <button class="drawer-item" onclick="switchTab('files',this);loadFiles('')"><span>📁</span>Files</button>
  <button class="drawer-item" onclick="switchTab('plugins',this);searchPlugins(1)"><span>🧩</span>Plugins</button>
  <button class="drawer-item" onclick="switchTab('versions',this);loadPaperVersions()"><span>📦</span>Version</button>
  <button class="drawer-item" onclick="switchTab('backups',this);loadBackups()"><span>💾</span>Backup</button>
  <button class="drawer-item" onclick="switchTab('updater',this);loadUpdaterPlugins()"><span>🔄</span>Plugin Updater</button>
  <button class="drawer-item" onclick="switchTab('players',this)"><span>👥</span>Players</button>
  <button class="drawer-item" onclick="switchTab('props',this);loadProperties()"><span>⚙️</span>Properties</button>
  <button class="drawer-item" onclick="switchTab('tunnels',this)"><span>🌐</span>Tunnel</button>
</aside>

<main>
  <!-- 1. CONSOLE -->
  <div id="tab-console" class="tab active">
    <div class="power-grid">
      <button class="btn btn-green" onclick="power('start')">▶ Start</button>
      <button class="btn" onclick="power('restart')">🔄 Restart</button>
      <button class="btn btn-red" onclick="power('stop')">⏹ Stop</button>
      <button class="btn btn-dark" onclick="power('kill')">💀 Kill</button>
    </div>
    <div class="card" style="padding:11px">
      <div id="consoleBox" class="console-box">Server is offline. Tap Start to boot.</div>
      <div class="input-row">
        <input type="text" id="cmdInput" placeholder="Enter command (e.g. op player)..." onkeydown="if(event.key==='Enter')sendCmd()">
        <button class="btn" onclick="sendCmd()">Send</button>
      </div>
    </div>
  </div>

  <!-- 2. PRO FILE MANAGER -->
  <div id="tab-files" class="tab">
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
        <h3 style="margin:0">📁 File Manager (<span id="curPath">/</span>)</h3>
        <div style="display:flex;gap:6px">
          <button class="btn btn-dark" style="padding:6px 9px" onclick="createNewItem(true)">+ Folder</button>
          <button class="btn btn-dark" style="padding:6px 9px" onclick="createNewItem(false)">+ File</button>
          <button class="btn btn-dark" style="padding:6px 9px" onclick="goUp()">⬆ Back</button>
        </div>
      </div>
      <div class="input-row" style="margin-bottom:4px">
        <input type="file" id="fileUpload">
        <button class="btn btn-green" onclick="uploadFile()">Upload</button>
      </div>
      <div id="fileProgressWrap" class="progress-wrap"><div id="fileProgressBar" class="progress-bar"></div></div>
      <div id="fileProgressText" style="font-size:0.74rem;color:#93c5fd;margin:4px 0 8px 0;display:none"></div>
      <div class="input-row" style="margin-bottom:10px">
        <input type="text" id="fileUrlInput" placeholder="🔗 Auto-download MediaFire or direct file URL here...">
        <button class="btn" onclick="importFileUrl()">⬇ URL</button>
      </div>
      <div style="display:flex;justify-content:space-between;align-items:center;padding:9px 11px;background:#090d1a;border:1px solid var(--border);border-radius:11px;margin-bottom:8px">
        <label style="display:flex;align-items:center;gap:8px;font-size:0.82rem;font-weight:700;cursor:pointer">
          <input type="checkbox" id="selectAllFiles" style="width:17px;height:17px;flex:none" onchange="toggleAllFiles(this.checked)"> Select All
        </label>
        <div id="bulkFileActions" style="display:none;gap:6px">
          <button class="btn" style="padding:5px 9px;font-size:0.74rem" onclick="zipSelected()">📦 ZIP</button>
          <button class="btn btn-red" style="padding:5px 9px;font-size:0.74rem" onclick="deleteSelected()">🗑️ Delete</button>
        </div>
      </div>
      <div id="fileList"></div>
    </div>

    <div id="fileActionModal" style="display:none;position:fixed;inset:0;background:rgba(3,6,14,0.86);backdrop-filter:blur(4px);z-index:55;padding:16px" onclick="if(event.target===this)closeModal('fileActionModal')">
      <div style="max-width:400px;margin:18vh auto 0;background:#111827;border:1px solid var(--border);border-radius:16px;padding:16px">
        <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px;padding-bottom:8px;border-bottom:1px solid var(--border)">
          <h3 id="actMenuTitle" style="font-size:0.95rem;margin:0;word-break:break-all">File Options</h3>
          <button class="btn btn-dark" style="padding:4px 9px" onclick="closeModal('fileActionModal')">✕</button>
        </div>
        <div id="actMenuButtons" style="display:flex;flex-direction:column;gap:8px"></div>
      </div>
    </div>

    <div class="card" id="editorCard" style="display:none">
      <h3 id="editFileName">Edit File</h3>
      <textarea id="fileEditor" style="width:100%;height:240px;background:#04070f;color:#fff;border:1px solid var(--border);border-radius:10px;padding:10px;font-family:monospace;font-size:0.8rem"></textarea>
      <div class="input-row">
        <button class="btn btn-green" onclick="saveFile()">💾 Save</button>
        <button class="btn btn-dark" onclick="document.getElementById('editorCard').style.display='none'">Close</button>
      </div>
    </div>
  </div>

  <!-- 3. PRO PLUGIN STORE -->
  <div id="tab-plugins" class="tab">
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
        <h3 style="margin:0">🧩 Plugin Store (Modrinth + Spigot)</h3>
        <span id="pluginSrvVerBadge" class="badge online">Server: 26.3</span>
      </div>
      <button id="safeUpdateAllBtn" class="btn btn-green" style="width:100%;margin-bottom:10px;padding:11px" onclick="safeUpdateAllPlugins()">
        🔄 Safe Update All Core Plugins (Keeps config.yml)
      </button>
      <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:6px;margin-bottom:10px">
        <button class="btn" id="srcAllBtn" onclick="setPluginSource('all')">🌐 All (Both)</button>
        <button class="btn btn-dark" id="srcModBtn" onclick="setPluginSource('modrinth')">🟢 Modrinth</button>
        <button class="btn btn-dark" id="srcSpiBtn" onclick="setPluginSource('spigot')">🟠 Spigot</button>
      </div>
      <div class="input-row">
        <input type="text" id="pluginQuery" placeholder="Search plugins (Essentials, LuckPerms, VeinMiner...)" onkeydown="if(event.key==='Enter')searchPlugins(1)">
        <button class="btn" onclick="searchPlugins(1)">Search</button>
      </div>
      <div id="pluginResults" style="margin-top:12px"></div>
      <div style="display:flex;justify-content:space-between;align-items:center;margin-top:12px;padding-top:10px;border-top:1px solid var(--border)">
        <button class="btn btn-dark" id="prevPluginBtn" onclick="searchPlugins(pluginPage - 1)">◀ Prev</button>
        <span id="pluginPageLabel" style="font-size:0.82rem;color:var(--muted);font-weight:700">Page 1</span>
        <button class="btn btn-dark" id="nextPluginBtn" onclick="searchPlugins(pluginPage + 1)">Next ▶</button>
      </div>
    </div>
  </div>

  <div id="pluginDetailModal" style="display:none;position:fixed;inset:0;background:rgba(3,6,14,0.95);z-index:50;overflow-y:auto;padding:16px">
    <div style="max-width:640px;margin:auto;background:#111827;border:1px solid var(--border);border-radius:16px;padding:16px">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px">
        <button class="btn btn-dark" onclick="closeModal('pluginDetailModal')">⬅ Back</button>
        <span id="detSourceBadge" class="badge online">Modrinth</span>
      </div>
      <div style="display:flex;gap:12px;align-items:center;margin-bottom:12px">
        <img id="detIcon" src="" style="width:56px;height:56px;border-radius:12px;background:#090d1a;object-fit:cover">
        <div>
          <h2 id="detTitle" style="font-size:1.1rem;color:#fff">Plugin Name</h2>
          <p id="detMeta" style="font-size:0.76rem;color:var(--muted);margin-top:3px"></p>
        </div>
      </div>
      <button id="detDownloadBtn" class="btn btn-green" style="width:100%;margin-bottom:14px;padding:12px">⬇ Choose Version & Download</button>
      <h4 style="font-size:0.88rem;color:#fff;margin-bottom:6px">📋 Features, Commands & Guide:</h4>
      <div id="detBody" style="background:#04070f;border:1px solid var(--border);border-radius:10px;padding:12px;font-size:0.8rem;line-height:1.55;color:#cbd5e1;white-space:pre-wrap;max-height:360px;overflow-y:auto"></div>
    </div>
  </div>

  <div id="pluginVersionModal" style="display:none;position:fixed;inset:0;background:rgba(3,6,14,0.95);z-index:60;overflow-y:auto;padding:16px">
    <div style="max-width:640px;margin:auto;background:#111827;border:1px solid var(--border);border-radius:16px;padding:16px">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:12px">
        <button class="btn btn-dark" onclick="closeModal('pluginVersionModal')">⬅ Back</button>
        <span id="verModalSrvBadge" class="badge online">Server: 26.3</span>
      </div>
      <h3 id="verModalTitle" style="font-size:1rem;margin-bottom:4px">Select Plugin Version</h3>
      <p style="font-size:0.78rem;color:var(--muted);margin-bottom:12px">Tap a compatible version below to install into /plugins:</p>
      <div id="verModalList"></div>
    </div>
  </div>

  <!-- 4. PAPERMC VERSION + BUILD SELECTOR -->
  <div id="tab-versions" class="tab">
    <div class="paper-hero">
      <div>
        <div style="display:flex;align-items:center;gap:8px">
          <span style="font-size:1.4rem">📄</span>
          <h3 style="margin:0;font-size:1.08rem;color:#fff">PaperMC Engine</h3>
          <span class="badge online" style="font-size:0.65rem">SELECTED</span>
        </div>
        <div style="font-size:0.76rem;color:#93c5fd;margin-top:4px">Official High-Performance PaperMC Builds</div>
      </div>
      <div style="text-align:right">
        <div style="font-size:0.68rem;color:var(--muted);font-weight:700">INSTALLED</div>
        <div id="activePaperBadge" style="font-weight:900;font-size:1.08rem;color:#34d399">26.3</div>
      </div>
    </div>

    <div class="card">
      <h3 style="margin-bottom:12px">🎯 Choose PaperMC Version & Build</h3>
      <label style="display:block;font-size:0.78rem;color:var(--muted);margin-bottom:6px;font-weight:700">1. Select Minecraft Version:</label>
      <select id="paperVersionSelect" style="width:100%;padding:12px;font-size:0.92rem;font-weight:700;margin-bottom:14px;border-color:var(--accent)" onchange="onPaperVerDropdownChange(this.value)">
        <option value="26.3">PaperMC 26.3</option>
        <option value="26.2">PaperMC 26.2</option>
        <option value="26.1.2">PaperMC 26.1.2</option>
        <option value="1.21.11">PaperMC 1.21.11</option>
        <option value="1.21.4">PaperMC 1.21.4</option>
        <option value="1.20.4">PaperMC 1.20.4</option>
      </select>

      <label style="display:block;font-size:0.78rem;color:var(--muted);margin-bottom:6px;font-weight:700">2. Select Build Number:</label>
      <select id="paperBuildSelect" style="width:100%;padding:12px;font-size:0.92rem;font-weight:700;margin-bottom:16px" onchange="updateInstallBtnText()">
        <option value="latest">⚡ Latest Recommended Build</option>
      </select>

      <button id="megaInstallBtn" class="btn btn-green" style="width:100%;padding:13px;font-size:0.92rem" onclick="installVersion()">
        ⬇ Install PaperMC 26.3 (Latest Build)
      </button>
    </div>
  </div>

  <!-- 5. PRO BACKUPS -->
  <div id="tab-backups" class="tab">
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
        <h3 style="margin:0">💾 Server Backups</h3>
        <button class="btn btn-green" onclick="createBackup()">+ Create Backup</button>
      </div>
      <p style="font-size:0.78rem;color:var(--muted);margin-bottom:8px">🔗 Import Backup from MediaFire or Direct ZIP Link:</p>
      <div class="input-row"><input type="text" id="backupUrlInput" placeholder="Paste MediaFire or direct .zip link..."></div>
      <div style="display:flex;justify-content:space-between;align-items:center;margin-top:8px;gap:8px">
        <label style="display:flex;align-items:center;gap:6px;font-size:0.78rem">
          <input type="checkbox" id="backupAutoRestore" checked style="width:16px;height:16px;flex:none"> Auto-Restore after download
        </label>
        <button class="btn" onclick="importBackupUrl()">⬇ Download & Import</button>
      </div>
      <div class="input-row" style="margin-top:12px;padding-top:10px;border-top:1px solid var(--border)">
        <input type="file" id="backupFileUpload" accept=".zip">
        <button class="btn btn-dark" onclick="uploadBackupFile()">Upload .zip</button>
      </div>
      <div id="backupProgressWrap" class="progress-wrap"><div id="backupProgressBar" class="progress-bar"></div></div>
      <div id="backupProgressText" style="font-size:0.74rem;color:#93c5fd;margin-top:4px;display:none"></div>
    </div>
    <div class="card">
      <h3>📦 Saved Backups</h3>
      <div id="backupList"></div>
    </div>
  </div>

  <!-- 5B. 1-CLICK PLUGIN UPDATER -->
  <div id="tab-updater" class="tab">
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
        <h3 style="margin:0">🔄 1-Click Plugin Updater</h3>
        <span class="badge online">Safe Mode</span>
      </div>
      <p style="font-size:0.78rem;color:var(--muted);margin-bottom:12px">
        Ek click mein saare core plugins (ViaVersion, ViaBackwards, TAB, PlayerKits2, AxAFKZone, FastAsyncWorldEdit, AxPlayerWarps, AxTrade, BetterRTP, DailyRewards) latest version par update ho jayenge. Aapki <b>config.yml</b>, data aur world files bilkul safe rahengi!
      </p>
      <button id="oneClickUpdaterBtn" class="btn btn-green" style="width:100%;padding:13px;font-size:0.9rem;margin-bottom:10px" onclick="runOneClickUpdater()">
        🚀 Update All Plugins (1-Click)
      </button>
      <div id="updaterLogBox" class="console-box" style="height:150px;display:none"></div>
    </div>
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:8px">
        <h3 style="margin:0">📦 Installed Plugins (<span id="installedPluginCount">0</span>)</h3>
        <button class="btn btn-dark" style="padding:5px 9px;font-size:0.74rem" onclick="loadUpdaterPlugins()">Refresh</button>
      </div>
      <div id="updaterPluginList"></div>
    </div>
  </div>

  <!-- 6. PLAYERS -->
  <div id="tab-players" class="tab">
    <div class="card">
      <h3>👥 Quick Player Actions</h3>
      <div class="input-row"><input type="text" id="playerName" placeholder="Minecraft Username"></div>
      <div style="display:grid;grid-template-columns:repeat(3,1fr);gap:8px;margin-top:10px">
        <button class="btn btn-green" onclick="playerCmd('op')">OP</button>
        <button class="btn btn-dark" onclick="playerCmd('deop')">De-OP</button>
        <button class="btn btn-red" onclick="playerCmd('ban')">Ban</button>
      </div>
    </div>
  </div>

  <!-- 7. ATERNOS BOX-BY-BOX SERVER PROPERTIES -->
  <div id="tab-props" class="tab">
    <div class="card">
      <div style="display:flex;justify-content:space-between;align-items:center;margin-bottom:10px">
        <h3 style="margin:0">⚙️ Server Properties</h3>
        <button class="btn btn-green" onclick="saveProperties()">💾 Save All</button>
      </div>
      <div class="input-row" style="margin-bottom:12px">
        <input type="text" id="propSearchInput" placeholder="🔍 Filter properties (online, pvp, flight, nether)..." oninput="filterPropBoxes(this.value)">
      </div>
      <div id="aternosPropsGrid" class="props-grid"></div>
    </div>
  </div>

  <!-- 8. TUNNELS (PLAYIT.GG + MINEKUBE connect-spigot.jar) -->
  <div id="tab-tunnels" class="tab">
    <div class="card">
      <h3>🌐 1. Playit.gg Tunnel (Public IP / Secret Key)</h3>
      <div class="input-row"><input type="text" id="playitKeyInput" placeholder="Paste Playit.gg Secret Key..."></div>
      <div style="display:grid;grid-template-columns:1fr 1fr;gap:8px;margin-top:8px">
        <button class="btn btn-green" onclick="controlPlayit('start')">▶ Connect Playit</button>
        <button class="btn btn-red" onclick="controlPlayit('stop')">⏹ Stop</button>
      </div>
    </div>
    <div class="card">
      <h3>🚀 2. MineKube Connect (connect-spigot.jar)</h3>
      <button id="mkInstallBtn" class="btn btn-green" style="width:100%;margin-bottom:12px" onclick="autoInstallMinekube()">⬇ Auto-Install connect-spigot.jar (MineKube)</button>
      <div class="input-row"><input type="text" id="mkEndpoint" value="minxsmp" placeholder="Endpoint Name (e.g. minxsmp)"></div>
      <div class="input-row"><input type="text" id="mkTokenInput" placeholder="Paste MineKube Token (if given)..."></div>
      <button class="btn" style="width:100%;margin-top:8px" onclick="saveMkConfig()">💾 Save Endpoint & Token to config.yml</button>
    </div>
    <div class="card">
      <h3>📡 Live Tunnel Logs</h3>
      <div id="tunnelBox" class="console-box" style="height:130px"></div>
    </div>
    <div class="card">
      <h3>🛠️ Server RAM Settings</h3>
      <div class="input-row"><input type="text" id="setRam" value="6600M" placeholder="e.g. 6600M"></div>
      <button class="btn btn-dark" style="width:100%;margin-top:8px" onclick="saveSettings()">Save RAM</button>
    </div>
  </div>
</main>

<script>
let currentDir = "", editingFile = "", pluginPage = 1, pluginSource = "all";
let selectedPaperVer = "26.3", activePaperVer = "26.3";

function toggleDrawer(force) {
  const d = document.getElementById("leftDrawer");
  const b = document.getElementById("drawerBackdrop");
  const open = force !== undefined ? force : !d.classList.contains("open");
  d.classList.toggle("open", open);
  b.classList.toggle("open", open);
}

function switchTab(id, el) {
  document.querySelectorAll(".tab").forEach(t => t.classList.remove("active"));
  document.querySelectorAll(".drawer-item").forEach(b => b.classList.remove("active"));
  document.getElementById("tab-" + id).classList.add("active");
  if (el) el.classList.add("active");
  toggleDrawer(false);
}

function closeModal(id) { document.getElementById(id).style.display = "none"; }

async function refreshStatus() {
  try {
    const r = await (await fetch("/api/status")).json();
    const badge = document.getElementById("statusBadge");
    const st = r.state || (r.online ? "online" : "offline");
    if (st === "online") {
      badge.textContent = "ONLINE";
      badge.className = "badge online";
    } else if (st === "starting") {
      badge.textContent = "STARTING...";
      badge.className = "badge starting";
    } else {
      badge.textContent = "OFFLINE";
      badge.className = "badge offline";
    }
    document.getElementById("verLabel").textContent = r.config.mcVersion || "26.3";
    const cBox = document.getElementById("consoleBox");
    cBox.textContent = r.logs.join("\n") || "Server is offline. Tap Start to boot.";
    cBox.scrollTop = cBox.scrollHeight;
    const tBox = document.getElementById("tunnelBox");
    tBox.textContent = r.tunnelLogs.join("\n") || "No tunnel activity yet.";
    tBox.scrollTop = tBox.scrollHeight;
  } catch (e) {}
}
setInterval(refreshStatus, 2000);
refreshStatus();
loadPaperVersions();

async function power(action) {
  const r = await (await fetch("/api/power", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action }) })).json();
  if (r.error) alert(r.error);
  refreshStatus();
}
async function sendCmd() {
  const inp = document.getElementById("cmdInput");
  if (!inp.value.trim()) return;
  await fetch("/api/command", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ cmd: inp.value }) });
  inp.value = ""; refreshStatus();
}
async function playerCmd(type) {
  const p = document.getElementById("playerName").value.trim();
  if (!p) return alert("Enter player name");
  await fetch("/api/command", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ cmd: `${type} ${p}` }) });
  alert(`Sent /${type} ${p}`);
}
async function controlPlayit(action) {
  await fetch("/api/playit", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ action, secretKey: document.getElementById("playitKeyInput").value }) });
  refreshStatus();
}
async function autoInstallMinekube() {
  const btn = document.getElementById("mkInstallBtn");
  btn.disabled = true; btn.textContent = "⏳ Downloading connect-spigot.jar...";
  const r = await (await fetch("/api/minekube/auto-install", { method: "POST" })).json();
  btn.disabled = false; btn.textContent = "⬇ Auto-Install connect-spigot.jar (MineKube)";
  alert(r.ok ? `✅ Installed ${r.filename}! Restart server from Console.` : `❌ Error: ${r.error}`);
  refreshStatus();
}
async function saveMkConfig() {
  const r = await (await fetch("/api/minekube/save-config", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ endpoint: document.getElementById("mkEndpoint").value, token: document.getElementById("mkTokenInput").value }) })).json();
  alert(r.ok ? "✅ Endpoint & Token saved in config.yml! Restart server." : "❌ Error: " + r.error);
}

async function safeUpdateAllPlugins() {
  const btn = document.getElementById("safeUpdateAllBtn");
  btn.disabled = true; btn.textContent = "⏳ Updating core plugins safely...";
  const r = await (await fetch("/api/plugins/update-all", { method: "POST" })).json();
  btn.disabled = false; btn.textContent = "🔄 Safe Update All Core Plugins (Keeps config.yml)";
  if (r.ok) {
    alert((r.results || []).join("\n") + "\n\nRestart server from Console to load updated plugins.");
  } else {
    alert("❌ Error: " + r.error);
  }
  refreshStatus();
}

async function loadUpdaterPlugins() {
  const box = document.getElementById("updaterPluginList");
  box.innerHTML = "<p style='font-size:0.8rem;color:var(--muted)'>Loading installed plugins...</p>";
  try {
    const r = await (await fetch("/api/plugins/list")).json();
    const list = r.plugins || [];
    document.getElementById("installedPluginCount").textContent = list.length;
    box.innerHTML = list.map(p => `
      <div class="list-item">
        <span style="flex:1;min-width:0;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">🧩 ${p.name}</span>
        <span style="font-size:0.72rem;color:var(--muted)">${p.sizeKB} KB</span>
      </div>`).join("") || "<p style='font-size:0.8rem;color:var(--muted)'>No .jar plugins found.</p>";
  } catch (e) {
    box.innerHTML = "<p style='font-size:0.8rem;color:#f87171'>Failed to load plugins.</p>";
  }
}

async function runOneClickUpdater() {
  const btn = document.getElementById("oneClickUpdaterBtn");
  const logBox = document.getElementById("updaterLogBox");
  btn.disabled = true;
  btn.textContent = "⏳ Updating all plugins safely...";
  logBox.style.display = "block";
  logBox.textContent = "Starting 1-Click Safe Plugin Updater...\n(Old jars will be moved to /data/server/plugins_old_backup)";
  try {
    const r = await (await fetch("/api/plugins/update-all", { method: "POST" })).json();
    if (r.ok) {
      logBox.textContent = (r.results || []).join("\n") + "\n\n✅ Done! Restart server from Console to apply updates.";
      loadUpdaterPlugins();
    } else {
      logBox.textContent = "❌ Error: " + (r.error || "Unknown error");
    }
  } catch (e) {
    logBox.textContent = "❌ Request failed: " + e.message;
  }
  btn.disabled = false;
  btn.textContent = "🚀 Update All Plugins (1-Click)";
  refreshStatus();
}

async function loadFiles(p) {
  currentDir = p;
  document.getElementById("curPath").textContent = "/" + p;
  document.getElementById("selectAllFiles").checked = false;
  document.getElementById("bulkFileActions").style.display = "none";
  const list = await (await fetch("/api/files?path=" + encodeURIComponent(p))).json();
  const box = document.getElementById("fileList");
  box.innerHTML = "";
  list.forEach(item => {
    const full = p ? `${p}/${item.name}` : item.name;
    const safeFull = full.replace(/'/g, "\\'");
    const safeName = item.name.replace(/'/g, "\\'");
    const div = document.createElement("div");
    div.className = "list-item";
    div.style.gap = "10px";
    div.innerHTML = `
      <input type="checkbox" class="file-chk" value="${full}" style="width:17px;height:17px;flex:none" onchange="updateBulkBar()">
      <span style="flex:1;min-width:0;cursor:pointer;white-space:nowrap;overflow:hidden;text-overflow:ellipsis" onclick="${item.isDir ? `loadFiles('${safeFull}')` : `editFile('${safeFull}')`}">
        ${item.isDir ? "📁" : (item.name.endsWith(".zip") ? "🗜️" : "📄")} ${item.name}
      </span>
      <button class="btn btn-dark" style="padding:4px 10px;font-size:1rem;font-weight:900;line-height:1" onclick="openFileMenu('${safeFull}','${safeName}',${item.isDir})">⋮</button>
    `;
    box.appendChild(div);
  });
}
function toggleAllFiles(checked) { document.querySelectorAll(".file-chk").forEach(c => c.checked = checked); updateBulkBar(); }
function getSelectedPaths() { return Array.from(document.querySelectorAll(".file-chk:checked")).map(c => c.value); }
function updateBulkBar() { document.getElementById("bulkFileActions").style.display = getSelectedPaths().length ? "flex" : "none"; }
function openFileMenu(fullPath, name, isDir) {
  document.getElementById("actMenuTitle").textContent = (isDir ? "📁 " : "📄 ") + name;
  const sp = fullPath.replace(/'/g, "\\'"), sn = name.replace(/'/g, "\\'");
  let btns = `<button class="btn btn-dark" style="text-align:left" onclick="closeModal('fileActionModal');renameItem('${sp}','${sn}')">✏️ Rename</button>
              <button class="btn btn-dark" style="text-align:left" onclick="closeModal('fileActionModal');zipSingle('${sp}')">📦 Archive (ZIP)</button>`;
  if (!isDir && name.toLowerCase().endsWith(".zip")) btns += `<button class="btn btn-dark" style="text-align:left" onclick="closeModal('fileActionModal');extractZip('${sp}')">📂 Extract (Unzip)</button>`;
  if (!isDir) btns += `<button class="btn btn-dark" style="text-align:left" onclick="closeModal('fileActionModal');window.location.href='/api/files/download?path='+encodeURIComponent('${sp}')">📥 Download</button>`;
  btns += `<button class="btn btn-red" style="text-align:left;margin-top:4px" onclick="closeModal('fileActionModal');delFile('${sp}')">🗑️ Delete</button>`;
  document.getElementById("actMenuButtons").innerHTML = btns;
  document.getElementById("fileActionModal").style.display = "block";
}
async function createNewItem(isDir) {
  const name = prompt(isDir ? "New folder name:" : "New file name:");
  if (!name || !name.trim()) return;
  const target = currentDir ? `${currentDir}/${name.trim()}` : name.trim();
  await fetch(isDir ? "/api/files/mkdir" : "/api/files/save", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: target, content: "" }) });
  loadFiles(currentDir);
}
async function renameItem(oldPath, oldName) {
  const newName = prompt("Enter new name:", oldName);
  if (!newName || !newName.trim() || newName === oldName) return;
  await fetch("/api/files/rename", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ oldPath, newName: newName.trim() }) });
  loadFiles(currentDir);
}
async function zipSingle(p) {
  const r = await (await fetch("/api/files/zip", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ paths: [p], currentDir }) })).json();
  alert(r.ok ? "📦 Created " + r.zipName : "❌ " + r.error); loadFiles(currentDir);
}
async function zipSelected() {
  const paths = getSelectedPaths(); if (!paths.length) return;
  const r = await (await fetch("/api/files/zip", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ paths, currentDir }) })).json();
  alert(r.ok ? "📦 Created " + r.zipName : "❌ " + r.error); loadFiles(currentDir);
}
async function extractZip(p) {
  const r = await (await fetch("/api/files/extract", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: p }) })).json();
  alert(r.ok ? "📂 Extracted!" : "❌ " + r.error); loadFiles(currentDir);
}
async function deleteSelected() {
  const paths = getSelectedPaths(); if (!paths.length || !confirm(`Delete ${paths.length} selected items?`)) return;
  await fetch("/api/files/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ paths }) });
  loadFiles(currentDir);
}
function goUp() { if (!currentDir) return; const parts = currentDir.split("/"); parts.pop(); loadFiles(parts.join("/")); }
async function editFile(p) {
  editingFile = p; const r = await (await fetch("/api/files/read?path=" + encodeURIComponent(p))).json();
  document.getElementById("editFileName").textContent = p; document.getElementById("fileEditor").value = r.content;
  document.getElementById("editorCard").style.display = "block";
}
async function saveFile() { await fetch("/api/files/save", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: editingFile, content: document.getElementById("fileEditor").value }) }); alert("Saved!"); }

function uploadWithProgress(url, formData, wrapId, barId, txtId, onDone) {
  const wrap = document.getElementById(wrapId), bar = document.getElementById(barId), txt = document.getElementById(txtId);
  wrap.style.display = "block"; txt.style.display = "block"; bar.style.width = "0%"; txt.textContent = "Uploading... 0%";
  const xhr = new XMLHttpRequest();
  xhr.open("POST", url, true);
  xhr.upload.onprogress = e => {
    if (e.lengthComputable) {
      const pct = Math.round((e.loaded / e.total) * 100);
      bar.style.width = pct + "%";
      txt.textContent = `Uploading... ${pct}%`;
    }
  };
  xhr.onload = () => {
    wrap.style.display = "none"; txt.style.display = "none";
    try {
      const res = JSON.parse(xhr.responseText);
      if (xhr.status >= 200 && xhr.status < 300 && res.ok) onDone(res);
      else alert("❌ Upload failed: " + (res.error || xhr.statusText));
    } catch (e) { alert("❌ Upload error"); }
  };
  xhr.onerror = () => { wrap.style.display = "none"; txt.style.display = "none"; alert("❌ Network error during upload"); };
  xhr.send(formData);
}

function uploadFile() {
  const f = document.getElementById("fileUpload").files[0]; if (!f) return alert("Select a file first!");
  const fd = new FormData(); fd.append("file", f); fd.append("path", currentDir);
  uploadWithProgress("/api/files/upload", fd, "fileProgressWrap", "fileProgressBar", "fileProgressText", () => {
    document.getElementById("fileUpload").value = "";
    loadFiles(currentDir);
  });
}
async function importFileUrl() {
  const url = document.getElementById("fileUrlInput").value.trim();
  if (!url) return alert("Paste a MediaFire or direct URL!");
  alert("Auto-downloading file...");
  const r = await (await fetch("/api/files/import-url", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, path: currentDir }) })).json();
  if (r.ok) { alert("✅ Downloaded: " + r.filename); document.getElementById("fileUrlInput").value = ""; loadFiles(currentDir); }
  else alert("❌ " + r.error);
}
async function delFile(p) { if (!confirm("Delete " + p + "?")) return; await fetch("/api/files/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ path: p }) }); loadFiles(currentDir); }

function setPluginSource(src) {
  pluginSource = src;
  document.getElementById("srcAllBtn").className = src === "all" ? "btn" : "btn btn-dark";
  document.getElementById("srcModBtn").className = src === "modrinth" ? "btn" : "btn btn-dark";
  document.getElementById("srcSpiBtn").className = src === "spigot" ? "btn" : "btn btn-dark";
  searchPlugins(1);
}
async function searchPlugins(page = 1) {
  if (page < 1) page = 1; pluginPage = page;
  const q = document.getElementById("pluginQuery").value;
  const box = document.getElementById("pluginResults");
  box.innerHTML = "<p style='font-size:0.82rem;color:var(--muted);text-align:center;padding:16px'>Loading plugins...</p>";
  const data = await (await fetch("/api/plugins/search", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ query: q, source: pluginSource, page }) })).json();
  const hits = data.hits || [];
  document.getElementById("pluginSrvVerBadge").textContent = "Server: " + (data.srvVer || "26.3");
  document.getElementById("pluginPageLabel").textContent = "Page " + pluginPage;
  document.getElementById("prevPluginBtn").disabled = pluginPage <= 1;
  document.getElementById("nextPluginBtn").disabled = hits.length === 0;
  box.innerHTML = hits.map(h => {
    const compatBadge = h.compatible ? '<span class="badge online" style="font-size:0.66rem">✅ Compatible</span>' : '<span class="badge offline" style="font-size:0.66rem">⚠️ Check Version</span>';
    const srcTag = h.source === "modrinth" ? "🟢 Modrinth" : "🟠 Spigot";
    const versPreview = (h.versions || []).slice(-3).join(", ") || "Universal";
    const safeTitle = h.title.replace(/'/g, "\\'");
    return `<div class="list-item" style="gap:10px;align-items:flex-start;padding:12px 6px">
      <img src="${h.icon}" onerror="this.src='https://cdn.modrinth.com/assets/unknown_server.png'" style="width:46px;height:46px;border-radius:10px;background:#090d1a;object-fit:cover;flex-shrink:0;cursor:pointer" onclick="openPluginDetails('${h.source}','${h.id}')">
      <div style="flex:1;min-width:0;cursor:pointer" onclick="openPluginDetails('${h.source}','${h.id}')">
        <div style="font-weight:700;color:#fff;font-size:0.9rem">${h.title}</div>
        <div style="font-size:0.74rem;color:var(--muted);margin:2px 0;display:-webkit-box;-webkit-line-clamp:2;-webkit-box-orient:vertical;overflow:hidden">${h.description}</div>
        <div style="display:flex;flex-wrap:wrap;gap:5px;align-items:center;margin-top:4px">${compatBadge}<span style="font-size:0.68rem;color:#93c5fd">${srcTag} • MC: ${versPreview}</span></div>
      </div>
      <button class="btn btn-green" style="padding:7px 11px;font-size:0.76rem;flex-shrink:0" onclick="openVersionSelector('${h.source}','${h.id}','${safeTitle}')">⬇ Download</button>
    </div>`;
  }).join("") || "<p style='font-size:0.82rem;color:var(--muted);text-align:center'>No plugins found.</p>";
}
async function openPluginDetails(source, id) {
  document.getElementById("pluginDetailModal").style.display = "block";
  document.getElementById("detTitle").textContent = "Loading...";
  document.getElementById("detBody").textContent = "Fetching details...";
  const d = await (await fetch(`/api/plugins/details?source=${source}&id=${id}`)).json();
  document.getElementById("detIcon").src = d.icon;
  document.getElementById("detTitle").textContent = d.title;
  document.getElementById("detSourceBadge").textContent = d.source;
  document.getElementById("detMeta").textContent = `Downloads: ${(d.downloads || 0).toLocaleString()} • Versions: ${(d.versions || []).slice(-5).join(", ") || "All"}`;
  document.getElementById("detBody").textContent = d.body;
  document.getElementById("detDownloadBtn").onclick = () => { closeModal("pluginDetailModal"); openVersionSelector(source, id, d.title); };
}
async function openVersionSelector(source, id, title) {
  document.getElementById("pluginVersionModal").style.display = "block";
  document.getElementById("verModalTitle").textContent = "Versions: " + title;
  const listBox = document.getElementById("verModalList");
  listBox.innerHTML = "<p style='font-size:0.82rem;color:var(--muted);padding:12px'>Fetching versions...</p>";
  const data = await (await fetch(`/api/plugins/versions?source=${source}&id=${id}`)).json();
  document.getElementById("verModalSrvBadge").textContent = "Server: " + data.srvVer;
  listBox.innerHTML = (data.versions || []).map(v => {
    const badge = v.compatible ? '<span class="badge online" style="font-size:0.66rem">✅ Compatible</span>' : '<span class="badge offline" style="font-size:0.66rem">⚠️ Incompatible</span>';
    const mcList = (v.gameVersions || []).slice(-4).join(", ") || "Any";
    return `<div class="list-item" style="gap:8px"><div style="flex:1;min-width:0"><div style="font-weight:700;color:#fff;font-size:0.84rem">${v.name}</div><div style="margin-top:3px">${badge} <span style="font-size:0.7rem;color:var(--muted)">MC: ${mcList}</span></div></div><button class="btn btn-green" style="padding:6px 10px;font-size:0.75rem" onclick="installSpecificVersion('${v.downloadUrl}','${v.filename}')">Install</button></div>`;
  }).join("") || "<p style='color:var(--muted)'>No versions found.</p>";
}
async function installSpecificVersion(downloadUrl, filename) {
  alert("Downloading " + filename + "...");
  const r = await (await fetch("/api/plugins/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ downloadUrl, filename }) })).json();
  if (r.ok) { alert("✅ Installed " + r.filename + "!"); closeModal("pluginVersionModal"); } else alert("❌ " + r.error);
}

async function loadPaperVersions() {
  const verSel = document.getElementById("paperVersionSelect");
  try {
    const data = await (await fetch("/api/paper/versions")).json();
    activePaperVer = data.current || "26.3";
    selectedPaperVer = activePaperVer;
    document.getElementById("activePaperBadge").textContent = activePaperVer;
    const list = (data.versions && data.versions.length) ? data.versions : ["26.3","26.2","26.1.2","26.1.1","26.1","1.21.11","1.21.4","1.20.4","1.19.4","1.18.2","1.16.5","1.12.2","1.8.8"];
    verSel.innerHTML = list.map(v => {
      const tag = v === activePaperVer ? " (Currently Installed)" : "";
      return `<option value="${v}" ${v === selectedPaperVer ? "selected" : ""}>PaperMC ${v}${tag}</option>`;
    }).join("");
  } catch (e) {}
  await onPaperVerDropdownChange(selectedPaperVer);
}
async function onPaperVerDropdownChange(ver) {
  if (!ver) return;
  selectedPaperVer = ver;
  const bSel = document.getElementById("paperBuildSelect");
  bSel.innerHTML = '<option value="latest">⚡ Loading builds...</option>';
  updateInstallBtnText();
  try {
    const bData = await (await fetch("/api/paper/builds/" + encodeURIComponent(ver))).json();
    const builds = bData.builds || [];
    bSel.innerHTML = (builds.length && builds[0] !== "latest")
      ? builds.map((b, i) => i === 0 ? `<option value="${b}">Build #${b} (Latest Recommended)</option>` : `<option value="${b}">Build #${b}</option>`).join("")
      : '<option value="latest">⚡ Latest Recommended Build</option>';
  } catch (e) { bSel.innerHTML = '<option value="latest">⚡ Latest Recommended Build</option>'; }
  updateInstallBtnText();
}
function updateInstallBtnText() {
  const bVal = document.getElementById("paperBuildSelect").value || "latest";
  const bLabel = bVal === "latest" ? "Latest Build" : "Build #" + bVal;
  document.getElementById("megaInstallBtn").textContent = `⬇ Install PaperMC ${selectedPaperVer} (${bLabel})`;
}
async function installVersion() {
  const build = document.getElementById("paperBuildSelect").value || "latest";
  const btn = document.getElementById("megaInstallBtn");
  btn.disabled = true; btn.textContent = `⏳ Downloading PaperMC ${selectedPaperVer}...`;
  const r = await (await fetch("/api/version/install", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ version: selectedPaperVer, build }) })).json();
  btn.disabled = false; updateInstallBtnText();
  if (r.ok) { alert(`✅ PaperMC ${r.version} (Build #${r.build}) Installed!`); loadPaperVersions(); refreshStatus(); }
  else alert("❌ " + r.error);
}

async function loadBackups() {
  const list = await (await fetch("/api/backups")).json();
  document.getElementById("backupList").innerHTML = list.map(b => `
    <div class="list-item" style="gap:6px">
      <div style="flex:1;min-width:0">
        <div style="font-weight:700;color:#fff;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">${b.name}</div>
        <div style="font-size:0.72rem;color:var(--muted)">${b.sizeMB} MB</div>
      </div>
      <button class="btn btn-green" style="padding:5px 8px;font-size:0.72rem" onclick="restoreBackup('${b.name}')">Restore</button>
      <button class="btn btn-dark" style="padding:5px 8px;font-size:0.72rem" onclick="window.location.href='/api/backups/download?name='+encodeURIComponent('${b.name}')">⬇</button>
      <button class="btn btn-red" style="padding:5px 8px;font-size:0.72rem" onclick="deleteBackup('${b.name}')">Del</button>
    </div>`).join("") || "<p style='font-size:0.8rem;color:var(--muted)'>No backups yet.</p>";
}
async function createBackup() { alert("Creating backup..."); await fetch("/api/backups/create", { method: "POST" }); loadBackups(); }
async function importBackupUrl() {
  const url = document.getElementById("backupUrlInput").value.trim();
  const autoRestore = document.getElementById("backupAutoRestore").checked;
  if (!url) return alert("Paste a MediaFire or direct .zip URL!");
  alert("Downloading backup from URL...");
  const r = await (await fetch("/api/backups/import-url", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ url, autoRestore }) })).json();
  if (r.ok) { alert(r.restored ? "✅ Downloaded & Restored Safely!" : "✅ Downloaded: " + r.name); document.getElementById("backupUrlInput").value = ""; loadBackups(); }
  else alert("❌ " + r.error);
}
function uploadBackupFile() {
  const f = document.getElementById("backupFileUpload").files[0]; if (!f) return alert("Select a .zip file first!");
  const fd = new FormData(); fd.append("file", f);
  uploadWithProgress("/api/backups/upload", fd, "backupProgressWrap", "backupProgressBar", "backupProgressText", () => {
    document.getElementById("backupFileUpload").value = "";
    alert("✅ Uploaded!");
    loadBackups();
  });
}
async function restoreBackup(name) { if (!confirm("Restore " + name + "?")) return; await fetch("/api/backups/restore", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) }); alert("✅ Restored Safely!"); }
async function deleteBackup(name) { if (!confirm("Delete " + name + "?")) return; await fetch("/api/backups/delete", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ name }) }); loadBackups(); }

const ATERNOS_SCHEMA = [
  { key: "motd", label: "Server MOTD", type: "text", def: "A MinxSMP Minecraft Server", wide: true },
  { key: "online-mode", label: "Online Mode (Cracked=OFF)", type: "bool", def: "false" },
  { key: "white-list", label: "Whitelist", type: "bool", def: "false" },
  { key: "pvp", label: "PvP Combat", type: "bool", def: "true" },
  { key: "allow-flight", label: "Allow Flight", type: "bool", def: "true" },
  { key: "enable-command-block", label: "Command Blocks", type: "bool", def: "true" },
  { key: "allow-nether", label: "Allow Nether", type: "bool", def: "true" },
  { key: "spawn-animals", label: "Spawn Animals", type: "bool", def: "true" },
  { key: "spawn-monsters", label: "Spawn Monsters", type: "bool", def: "true" },
  { key: "spawn-npcs", label: "Spawn Villagers/NPCs", type: "bool", def: "true" },
  { key: "hardcore", label: "Hardcore Mode", type: "bool", def: "false" },
  { key: "force-gamemode", label: "Force Gamemode", type: "bool", def: "false" },
  { key: "enforce-secure-profile", label: "Enforce Secure Profile", type: "bool", def: "false" },
  { key: "difficulty", label: "Difficulty", type: "select", options: ["peaceful","easy","normal","hard"], def: "normal" },
  { key: "gamemode", label: "Default Gamemode", type: "select", options: ["survival","creative","adventure","spectator"], def: "survival" },
  { key: "max-players", label: "Slots (Max Players)", type: "number", def: "50" },
  { key: "view-distance", label: "View Distance", type: "number", def: "8" },
  { key: "simulation-distance", label: "Simulation Distance", type: "number", def: "6" },
  { key: "spawn-protection", label: "Spawn Protection", type: "number", def: "0" },
  { key: "level-seed", label: "World Seed", type: "text", def: "" },
  { key: "level-type", label: "World Type", type: "select", options: ["minecraft:normal","minecraft:flat","minecraft:large_biomes","minecraft:amplified"], def: "minecraft:normal" },
  { key: "resource-pack", label: "Resource Pack URL", type: "text", def: "", wide: true }
];

function renderAternosBoxes(loadedProps = {}) {
  const grid = document.getElementById("aternosPropsGrid");
  const allKeys = new Set(ATERNOS_SCHEMA.map(s => s.key));
  let htmlOut = "";
  ATERNOS_SCHEMA.forEach(item => {
    const val = loadedProps[item.key] !== undefined ? String(loadedProps[item.key]) : item.def;
    let control = "";
    if (item.type === "bool") {
      const checked = val.toLowerCase() === "true" ? "checked" : "";
      control = `<div style="display:flex;align-items:center;justify-content:space-between"><span id="lbl_${item.key}" style="font-size:0.78rem;font-weight:800;color:${checked ? '#34d399' : '#f87171'}">${checked ? 'TRUE' : 'FALSE'}</span><label class="switch"><input type="checkbox" id="prop_${item.key}" ${checked} onchange="document.getElementById('lbl_${item.key}').textContent=this.checked?'TRUE':'FALSE';document.getElementById('lbl_${item.key}').style.color=this.checked?'#34d399':'#f87171'"><span class="slider"></span></label></div>`;
    } else if (item.type === "select") {
      control = `<select id="prop_${item.key}">${item.options.map(o => `<option value="${o}" ${val === o ? "selected" : ""}>${o}</option>`).join("")}</select>`;
    } else if (item.type === "number") {
      control = `<input type="number" id="prop_${item.key}" value="${val}">`;
    } else {
      control = `<input type="text" id="prop_${item.key}" value="${val.replace(/"/g, '&quot;')}">`;
    }
    htmlOut += `<div class="prop-box ${item.wide ? 'prop-box-wide' : ''}" data-search="${item.label.toLowerCase()} ${item.key.toLowerCase()}"><div><div class="prop-title">${item.label}</div><div class="prop-key">${item.key}</div></div>${control}</div>`;
  });
  Object.keys(loadedProps).forEach(k => {
    if (!allKeys.has(k)) {
      const v = String(loadedProps[k]);
      const isBool = v === "true" || v === "false";
      const ctrl = isBool
        ? `<div style="display:flex;align-items:center;justify-content:space-between"><span id="lbl_${k}" style="font-size:0.78rem;font-weight:800;color:${v==='true'?'#34d399':'#f87171'}">${v.toUpperCase()}</span><label class="switch"><input type="checkbox" id="prop_${k}" ${v==='true'?'checked':''} onchange="document.getElementById('lbl_${k}').textContent=this.checked?'TRUE':'FALSE';document.getElementById('lbl_${k}').style.color=this.checked?'#34d399':'#f87171'"><span class="slider"></span></label></div>`
        : `<input type="text" id="prop_${k}" value="${v.replace(/"/g, '&quot;')}">`;
      htmlOut += `<div class="prop-box" data-search="${k.toLowerCase()}"><div><div class="prop-title">${k}</div><div class="prop-key">${k}</div></div>${ctrl}</div>`;
    }
  });
  grid.innerHTML = htmlOut;
}
function filterPropBoxes(q) {
  const term = q.toLowerCase().trim();
  document.querySelectorAll("#aternosPropsGrid .prop-box").forEach(box => {
    box.style.display = box.dataset.search.includes(term) ? "flex" : "none";
  });
}
async function loadProperties() {
  const r = await (await fetch("/api/properties")).json();
  renderAternosBoxes(r.exists ? r.props : {});
}
async function saveProperties() {
  const props = {};
  document.querySelectorAll("#aternosPropsGrid [id^='prop_']").forEach(el => {
    const key = el.id.replace("prop_", "");
    props[key] = el.type === "checkbox" ? (el.checked ? "true" : "false") : el.value;
  });
  await fetch("/api/properties", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ props }) });
  alert("✅ All Server Properties Saved! Restart server to apply.");
}
async function saveSettings() {
  await fetch("/api/settings", { method: "POST", headers: {"Content-Type":"application/json"}, body: JSON.stringify({ ram: document.getElementById("setRam").value }) });
  alert("✅ RAM Saved!");
}
</script>
</body>
</html>
EOF_HTML

# 7. Free port 8080 safely & start panel
echo "[6/6] Freeing port 8080 & starting MinxPanel Mobile Pro v5.9..."
if command -v fuser >/dev/null 2>&1; then
  fuser -k 8080/tcp 2>/dev/null || true
elif command -v lsof >/dev/null 2>&1; then
  PID=$(lsof -t -i:8080 2>/dev/null || true)
  [ -n "$PID" ] && kill -9 $PID 2>/dev/null || true
fi
pkill -9 -f "node $BASE_DIR/panel/server.js" 2>/dev/null || true
sleep 1
nohup node "$BASE_DIR/panel/server.js" > "$BASE_DIR/panel/panel.log" 2>&1 &
sleep 2

echo "=================================================="
echo " ✅ MinxPanel Mobile Pro v5.9 Anti-Crash Ready!"
echo "=================================================="
cat "$BASE_DIR/panel/panel.log"
