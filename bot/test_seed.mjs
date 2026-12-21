// Unit tests for seed-workspace.mjs (node, no dependencies, no network):
//   node bot/test_seed.mjs
// Each case runs the real script as a child process against a throwaway home
// directory, the way entrypoint.sh runs it.
import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import crypto from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const here = path.dirname(fileURLToPath(import.meta.url));
const SCRIPT = path.join(here, "seed-workspace.mjs");
const SEED = path.join(here, "seed");
const HISTORY = path.join(here, "seed-history.json");
const NAMES = ["SOUL.md", "USER.md", "AGENTS.md", "BOOTSTRAP.md"];
const WALLET = "5GbydRVj98hQZvR2cf4t8WtcoUVjAuJykxxuqauiJpJqwB7m";
const sha = (s) => crypto.createHash("sha256").update(s).digest("hex");
const history = JSON.parse(fs.readFileSync(HISTORY, "utf8")).templates;
// The last OpenClaw-era templates (feat/hosted b53f6b6): what the bots running
// in production were seeded from, kept in seed-history.json.
const last = (name) => history[name][history[name].length - 1];
const PREV = { "AGENTS.md": last("AGENTS.md"), "BOOTSTRAP.md": last("BOOTSTRAP.md") };

// The renderer of seed-workspace.mjs (unchanged since the first seeded bots).
function render(text, vars) {
  return text
    .replace(/\{\{([#^])([A-Z_]+)\}\}([\s\S]*?)\{\{\/\2\}\}/g, (_, kind, name, body) =>
      (kind === "#") === Boolean(vars[name]) ? body : "")
    .replace(/\{\{([A-Z_]+)\}\}/g, (m, name) => (name in vars ? vars[name] : m));
}
const VARS = { NAME: "Smoke Otter", EMOJI: "🦦", OWNER_WALLET: WALLET };
const ENV = { BOT_DISPLAY_NAME: VARS.NAME, BOT_EMOJI: VARS.EMOJI, OWNER_WALLET_SS58: WALLET };
const current = (name, vars = VARS) => render(fs.readFileSync(path.join(SEED, name), "utf8"), vars);

function home() {
  return fs.mkdtempSync(path.join(os.tmpdir(), "fugal-seed-test-"));
}
const DEST = {
  "SOUL.md": [".hermes", "SOUL.md"],
  "USER.md": [".hermes", "memories", "USER.md"],
  "MEMORY.md": [".hermes", "memories", "MEMORY.md"],
  "AGENTS.md": ["workspace", "AGENTS.md"],
  "BOOTSTRAP.md": ["workspace", "BOOTSTRAP.md"],
};
const dest = (h, name) => path.join(h, ...DEST[name]);
function run(h, env = ENV) {
  const out = execFileSync(process.execPath, [SCRIPT], {
    env: { PATH: process.env.PATH, SEED_DIR: SEED, SEED_HISTORY: HISTORY, HOME: h, ...env },
    encoding: "utf8",
  });
  const line = out.split("\n").find((l) => l.includes("workspace seed:")) || "";
  return Object.fromEntries(line.replace(/.*workspace seed: /, "").split(", ").filter(Boolean).map((kv) => {
    const i = kv.indexOf("=");
    return [kv.slice(0, i), kv.slice(i + 1)];
  }));
}
const read = (h, name) => fs.readFileSync(dest(h, name), "utf8");
function write(h, name, text) {
  fs.mkdirSync(path.dirname(dest(h, name)), { recursive: true });
  fs.writeFileSync(dest(h, name), text);
}
function touch(h, ...rel) {
  fs.mkdirSync(path.join(h, ...rel.slice(0, -1)), { recursive: true });
  fs.writeFileSync(path.join(h, ...rel), "x: 1\n");
}
const configExists = (h) => touch(h, ".hermes", "config.yaml");
const state = (h) => JSON.parse(fs.readFileSync(path.join(h, ".hermes", "fugal-seed.json"), "utf8"));

const cases = [];
const test = (name, fn) => cases.push([name, fn]);

test("a new data directory gets every file where Hermes reads it, and their hashes are recorded", () => {
  const h = home();
  const r = run(h);
  for (const n of NAMES) assert.equal(r[n], "written", n);
  assert.equal(r["MEMORY.md"], "written");
  for (const n of NAMES) assert.equal(read(h, n), current(n), n);
  for (const n of NAMES) assert.equal(state(h).files[n].sha256, sha(current(n)), n);
  assert.equal(read(h, "MEMORY.md"), "");
  assert.equal((fs.statSync(dest(h, "AGENTS.md")).mode & 0o777), 0o600);
  assert.equal((fs.statSync(dest(h, "SOUL.md")).mode & 0o777), 0o600);
  assert.equal(fs.existsSync(path.join(h, "workspace", "IDENTITY.md")), false, "IDENTITY.md is folded into SOUL.md");
  configExists(h);
  const again = run(h);
  for (const n of NAMES) assert.equal(again[n], "current", n);
  assert.equal(again["MEMORY.md"], undefined, "MEMORY.md is never touched once there");
});

test("SOUL.md carries the identity (name, emoji) and the tone", () => {
  const soul = current("SOUL.md");
  assert.match(soul, /\*\*Name:\*\* Smoke Otter/);
  assert.match(soul, /\*\*Emoji:\*\* 🦦/);
  assert.match(soul, /No flattery, no filler/);
  const plain = current("SOUL.md", { NAME: "Fugal Bot", EMOJI: "", OWNER_WALLET: "" });
  assert.doesNotMatch(plain, /Emoji/);
});

test("USER.md is a list of Hermes memory entries (separated by \\n§\\n), within Hermes's 1375-character limit", () => {
  const entries = current("USER.md").split("\n§\n").map((e) => e.trim()).filter(Boolean);
  assert.equal(entries.length, 2);
  assert.match(entries[0], new RegExp(WALLET));
  assert.match(entries[1], /^Time zone: not known yet/);
  assert.ok(current("USER.md").length < 1375);
  const none = current("USER.md", { NAME: "Fugal Bot", EMOJI: "", OWNER_WALLET: "" });
  assert.equal(none.split("\n§\n").length, 1);
  assert.doesNotMatch(none, /§/);
});

test("AGENTS.md and BOOTSTRAP.md name Hermes's tools and paths, none of OpenClaw's", () => {
  const agents = current("AGENTS.md"), boot = current("BOOTSTRAP.md");
  for (const t of ["cronjob_manage", "no_agent: true", "/opt/fugal-bot/bin/taoq-job", "~/.hermes/scripts/",
    "web_extract", "browser_exec", "terminal", "skill_manage", "`memory` tool", "wrap_response"]) {
    assert.ok(agents.includes(t), `AGENTS.md mentions ${t}`);
  }
  for (const gone of ["dispatch_action", "automations", "sessionTarget", "agentTurn", "web_fetch", "memory_search",
    "USER.md", "MEMORY.md", "\`exec\`", "OpenClaw"]) {
    assert.ok(!agents.includes(gone), `AGENTS.md does not mention ${gone}`);
    assert.ok(!boot.includes(gone), `BOOTSTRAP.md does not mention ${gone}`);
  }
  for (const job of ["Daily briefing", "Daily stake report", "Subnet watch", "Hotkey watch", "Champion watch", "Weekly brief"]) {
    assert.ok(agents.includes(`"${job}"`), job);
  }
  for (const cron of ["0 8 * * *", "0 */6 * * *", "0 9 * * 1"]) assert.ok(agents.includes(cron), cron);
  assert.match(boot, /rm -f ~\/workspace\/BOOTSTRAP\.md/);
});

test("production case 1: an OpenClaw bot's unedited AGENTS.md / BOOTSTRAP.md (after migration) -> updated", () => {
  const h = home();
  touch(h, ".hermes", ".fugal-migrated-from-openclaw");   // migrated; no Hermes config yet
  write(h, "AGENTS.md", render(PREV["AGENTS.md"], VARS));
  write(h, "BOOTSTRAP.md", render(PREV["BOOTSTRAP.md"], VARS));
  const r = run(h);
  assert.equal(r["AGENTS.md"], "updated");
  assert.equal(r["BOOTSTRAP.md"], "updated");
  assert.equal(read(h, "AGENTS.md"), current("AGENTS.md"));
  assert.equal(read(h, "BOOTSTRAP.md"), current("BOOTSTRAP.md"));
  assert.equal(r["SOUL.md"], "written");
  assert.equal(state(h).files["AGENTS.md"].sha256, sha(current("AGENTS.md")));
});

test("production case 1b: a migrated bot whose BOOTSTRAP.md was retired does not get it back", () => {
  for (const marker of [[".hermes", ".fugal-migrated-from-openclaw"], [".hermes", "config.yaml"], [".openclaw", "openclaw.json"]]) {
    const h = home();
    touch(h, ...marker);
    write(h, "AGENTS.md", render(PREV["AGENTS.md"], VARS));
    const r = run(h);
    assert.equal(r["AGENTS.md"], "updated");
    assert.match(r["BOOTSTRAP.md"], /^skipped/, marker.join("/"));
    assert.equal(fs.existsSync(dest(h, "BOOTSTRAP.md")), false);
  }
});

test("production case 2: an edited AGENTS.md, a USER.md the memory tool rewrote, a migrated SOUL.md -> never touched", () => {
  const h = home();
  configExists(h);
  const edited = render(PREV["AGENTS.md"], VARS) + "\n## Learned\n\n- The user likes short answers.\n";
  write(h, "AGENTS.md", edited);
  const user = current("USER.md").replace(/not known yet\. Ask when[^\n]*/, "America/New_York") + "\n§\nFollows subnet 70";
  write(h, "USER.md", user);
  const soul = "# SOUL.md\n\nYou are Nimbus, a cloud. (migrated from OpenClaw)\n";
  write(h, "SOUL.md", soul);
  const before = fs.statSync(dest(h, "AGENTS.md")).mtimeMs;
  for (let i = 0; i < 2; i++) {
    const r = run(h);
    assert.equal(r["AGENTS.md"], "kept (edited)");
    assert.equal(r["USER.md"], "kept (edited)");
    assert.equal(r["SOUL.md"], "kept (edited)");
  }
  assert.equal(read(h, "AGENTS.md"), edited);
  assert.equal(read(h, "USER.md"), user);
  assert.equal(read(h, "SOUL.md"), soul);
  assert.equal(fs.statSync(dest(h, "AGENTS.md")).mtimeMs, before);
  assert.equal(state(h).files["AGENTS.md"], undefined, "no hash is claimed for a file we did not write");
});

test("a one-character edit counts as an edit", () => {
  const h = home();
  configExists(h);
  write(h, "AGENTS.md", render(PREV["AGENTS.md"], VARS).replace("House rules", "House Rules"));
  assert.equal(run(h)["AGENTS.md"], "kept (edited)");
});

test("every earlier shipped template, rendered with this bot's values, is updated", () => {
  for (const n of ["AGENTS.md", "BOOTSTRAP.md", "SOUL.md", "USER.md"]) {
    for (const t of history[n]) {
      const h = home();
      configExists(h);
      write(h, n, render(t, VARS));
      const r = run(h);
      assert.ok(["updated", "current"].includes(r[n]), `${n} ${sha(t).slice(0, 8)}: ${r[n]}`);
      assert.equal(read(h, n), current(n));
    }
  }
});

test("the OpenClaw-era templates are all still in seed-history.json (the migrator needs them)", () => {
  assert.ok(history["IDENTITY.md"].length >= 1);
  assert.ok(history["AGENTS.md"].some((t) => t.includes("dispatch_action")));
  assert.ok(history["USER.md"].some((t) => t.startsWith("# USER.md")));
  for (const n of NAMES) {
    assert.ok(!history[n].includes(fs.readFileSync(path.join(SEED, n), "utf8")), `${n}: the current template is not history yet`);
  }
});

test("an old template rendered with OTHER values (the name changed since) is left alone", () => {
  const h = home();
  configExists(h);
  write(h, "AGENTS.md", render(PREV["AGENTS.md"], { ...VARS, NAME: "Another Name" }));
  assert.equal(run(h)["AGENTS.md"], "kept (edited)");
});

test("without an owner address: the right variant is rendered and updated", () => {
  const h = home();
  configExists(h);
  const vars = { NAME: "Fugal Bot", EMOJI: "", OWNER_WALLET: "" };
  write(h, "AGENTS.md", render(PREV["AGENTS.md"], vars));
  const r = run(h, {});
  assert.equal(r["AGENTS.md"], "updated");
  assert.equal(read(h, "AGENTS.md"), current("AGENTS.md", vars));
});

test("a malformed owner address is dropped, not rendered", () => {
  const h = home();
  run(h, { ...ENV, OWNER_WALLET_SS58: "5`; rm -rf ~" });
  assert.doesNotMatch(read(h, "USER.md"), /rm -rf/);
  assert.equal(read(h, "USER.md"), current("USER.md", { ...VARS, OWNER_WALLET: "" }));
});

test("the recorded hash: a file this script wrote (from any later template) is updated", () => {
  const h = home();
  configExists(h);
  const futureOld = "# AGENTS.md - a version no history list knows\n";
  write(h, "AGENTS.md", futureOld);
  fs.writeFileSync(path.join(h, ".hermes", "fugal-seed.json"),
    JSON.stringify({ version: 1, files: { "AGENTS.md": { sha256: sha(futureOld) } } }));
  assert.equal(run(h)["AGENTS.md"], "updated");
  assert.equal(read(h, "AGENTS.md"), current("AGENTS.md"));
});

test("a symlink is never followed or replaced", () => {
  const h = home();
  configExists(h);
  fs.mkdirSync(path.join(h, "workspace"), { recursive: true });
  fs.symlinkSync("/nonexistent/target", dest(h, "AGENTS.md"));
  assert.equal(run(h)["AGENTS.md"], "kept (not a plain file)");
  assert.equal(fs.readlinkSync(dest(h, "AGENTS.md")), "/nonexistent/target");
});

test("an unreadable state file is ignored (history still applies)", () => {
  const h = home();
  configExists(h);
  fs.writeFileSync(path.join(h, ".hermes", "fugal-seed.json"), "not json");
  write(h, "AGENTS.md", render(PREV["AGENTS.md"], VARS));
  assert.equal(run(h)["AGENTS.md"], "updated");
  assert.equal(state(h).version, 1);
});

test("HERMES_HOME and FUGAL_WORKSPACE override the default places", () => {
  const h = home();
  const hh = path.join(h, "hh"), w = path.join(h, "w");
  run(h, { ...ENV, HERMES_HOME: hh, FUGAL_WORKSPACE: w });
  assert.ok(fs.existsSync(path.join(hh, "SOUL.md")));
  assert.ok(fs.existsSync(path.join(hh, "memories", "USER.md")));
  assert.ok(fs.existsSync(path.join(w, "AGENTS.md")));
  assert.equal(fs.existsSync(path.join(h, ".hermes")), false);
});

let failed = 0;
for (const [name, fn] of cases) {
  try {
    fn();
    console.log(`ok    ${name}`);
  } catch (e) {
    failed++;
    console.log(`FAIL  ${name}\n      ${e.message}`);
  }
}
console.log(`${cases.length - failed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
