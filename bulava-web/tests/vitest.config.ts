import { defineConfig } from "vitest/config";
export default defineConfig({ test: { include: ["tests/**/*.test.ts"], pool: "forks", testTimeout: 20_000, setupFiles: ["tests/setup.ts"] } });
