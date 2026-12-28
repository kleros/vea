import type { Config } from "jest";

const config: Config = {
  preset: "ts-jest",
  testEnvironment: "node",
  collectCoverage: true,
  collectCoverageFrom: ["**/*.ts"],
  // Placeholder RPC URLs for the variables consts/bridgeRoutes.ts requires at import
  setupFiles: ["<rootDir>/jest.setup.ts"],
  moduleNameMapper: {
    "^consts/(.*)$": "<rootDir>/src/consts/$1",
  },
};

export default config;
