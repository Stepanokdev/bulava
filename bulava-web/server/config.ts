import { homedir } from "node:os";
import { join, resolve } from "node:path";

const env = process.env;
const home = env.HOME || homedir();

export const config = {
  host: env.BULAVA_HOST || "127.0.0.1",
  port: Number(env.BULAVA_PORT || 8787),
  /** The one origin the browser may send changes from. */
  origin: env.BULAVA_ORIGIN || "http://localhost:5173",
  /** Database, password hash and signing key. The agent's own service cannot see this folder. */
  privateDir: resolve(env.BULAVA_PRIVATE_DIR || ".dev/private"),
  /** Attachments and chat context, which the agent has to read. */
  sharedDir: resolve(env.BULAVA_SHARED_DIR || ".dev/shared"),
  /** Where the agents ask for what they may do with other chats, and the command they ask with. */
  agentSocket: join(resolve(env.BULAVA_SHARED_DIR || ".dev/shared"), "agent.sock"),
  agentCommand: join(import.meta.dirname, "bulava-chat.mjs"),
  projectsDir: resolve(env.BULAVA_PROJECTS_DIR || ".dev/projects"),
  engineBin: resolve(env.BULAVA_ENGINE_BIN || "tests/fake-engine/bin"),
  engineVersion: env.BULAVA_ENGINE_VERSION || "dev",
  /** The Bulava version that engine belongs to. Without one, nobody looks for updates. */
  engineRelease: env.BULAVA_ENGINE_RELEASE || "",
  updateFeed: env.BULAVA_UPDATE_FEED || "https://bulava.app/appcast.xml",
  openaiUrl: "https://api.openai.com/v1",
  stateDir: resolve(env.SUPERVISOR_STATE_DIR || ".dev/state"),
  claudeDir: resolve(env.CLAUDE_CONFIG_DIR || join(home, ".claude")),
  /** The agents' own rootless Docker, never the one the server itself runs on. Empty when there is none. */
  dockerHost: env.DOCKER_HOST?.startsWith("unix:///run/user/") ? env.DOCKER_HOST : "",
  tmuxSocket: env.SUPERVISOR_TMUX_SOCKET || "bulava",
  webRoot: resolve(env.BULAVA_WEB_ROOT || "dist/web"),
  secureCookie: (env.BULAVA_ORIGIN || "").startsWith("https://"),
  /** How long after a delivery the session may still look idle, before Claude reports the turn it has begun. */
  settleMs: Number(env.BULAVA_SETTLE_MS || 8000),
  pollMs: Number(env.BULAVA_POLL_MS || 1000),
};
