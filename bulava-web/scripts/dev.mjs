// The server on this machine, against the stand-in engine. Password: "development".
import { spawn, spawnSync } from "node:child_process";
import { copyFileSync, cpSync, existsSync, mkdirSync } from "node:fs";
import { resolve } from "node:path";

const bin = resolve("tests/fake-engine/bin"), node = resolve("node_modules/node/bin/node");
const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, SUPERVISOR_STATE_DIR: resolve(".dev/state"), CLAUDE_CONFIG_DIR: resolve(".dev/claude"), DOCKER_HOST: "unix:///run/user/999/docker.sock" };
mkdirSync(env.SUPERVISOR_STATE_DIR, { recursive: true });
cpSync("tests/fake-engine/claude", env.CLAUDE_CONFIG_DIR, { recursive: true });
spawnSync(resolve("node_modules/.bin/esbuild"), ["server/main.ts", "--bundle", "--platform=node", "--format=esm", "--outfile=dist/server.mjs", "--external:node:sqlite"], { stdio: "inherit" });
copyFileSync("server/bulava-chat.mjs", "dist/bulava-chat.mjs");
if (!existsSync(".dev/private/password.json")) spawnSync(node, ["dist/server.mjs", "set-password"], { env, input: "development" });
console.log(`To add a passkey: ${spawnSync(node, ["dist/server.mjs", "passkey-link"], { env, encoding: "utf8" }).stdout.trim()}`);
spawn(node, ["dist/server.mjs"], { env, stdio: "inherit" });
