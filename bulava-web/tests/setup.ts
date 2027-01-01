import { cpSync, mkdtempSync, realpathSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

// Set before any server module reads its configuration.
const root = realpathSync(mkdtempSync(join(tmpdir(), "bulava-web-")));
const bin = resolve("tests/fake-engine/bin");
Object.assign(process.env, {
  BULAVA_ORIGIN: "https://bulava.test", BULAVA_PRIVATE_DIR: join(root, "private"), BULAVA_SHARED_DIR: join(root, "shared"), BULAVA_PROJECTS_DIR: join(root, "projects"),
  BULAVA_ENGINE_BIN: bin, SUPERVISOR_STATE_DIR: join(root, "state"), CLAUDE_CONFIG_DIR: join(root, "claude"), DOCKER_HOST: "unix:///run/user/999/docker.sock", BULAVA_POLL_MS: "100", BULAVA_SETTLE_MS: "700", PATH: `${bin}:${process.env.PATH}`,
  GIT_AUTHOR_NAME: "t", GIT_AUTHOR_EMAIL: "t@t", GIT_COMMITTER_NAME: "t", GIT_COMMITTER_EMAIL: "t@t",
});
cpSync("tests/fake-engine/claude", join(root, "claude"), { recursive: true });
