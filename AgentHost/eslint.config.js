import js from "@eslint/js";
import tseslint from "typescript-eslint";

/**
 * Type-aware rules live here; formatting and cheap rules live in `biome.json`.
 * Keep this list short: every rule must be one the codebase can stay clean on.
 */
export default tseslint.config(
  {
    ignores: ["node_modules/**", "../build/**", "scripts/**"],
  },
  js.configs.recommended,
  ...tseslint.configs.recommended,
  {
    files: ["src/**/*.ts", "tests/**/*.ts"],
    languageOptions: {
      parserOptions: {
        projectService: true,
        tsconfigRootDir: import.meta.dirname,
      },
    },
    rules: {
      // A promise nobody observes is a lost failure.
      "@typescript-eslint/no-floating-promises": "error",
      "@typescript-eslint/no-misused-promises": "error",
      "@typescript-eslint/await-thenable": "error",
      // Immutability is the default: mutable class fields must be deliberate.
      "@typescript-eslint/prefer-readonly": "error",
      // Discriminated unions (events, snapshots) must be handled exhaustively.
      "@typescript-eslint/switch-exhaustiveness-check": "error",
      "@typescript-eslint/no-explicit-any": "error",
      "@typescript-eslint/no-unused-vars": [
        "error",
        { argsIgnorePattern: "^_", varsIgnorePattern: "^_", ignoreRestSiblings: true },
      ],
      "no-control-regex": "off",
      "@typescript-eslint/ban-ts-comment": [
        "error",
        { "ts-ignore": true, "ts-expect-error": "allow-with-description" },
      ],
      "no-restricted-syntax": [
        "error",
        {
          selector: "TSAsExpression > TSAsExpression",
          message:
            "Double assertion (`as A as B`) bypasses both sides of the type system. Narrow with a guard/parser, or add a single documented assertion.",
        },
        {
          selector: "Property[key.name='ok'][value.value=false]",
          message:
            "Host responses carry no failure branch: throw a typed error instead of returning { ok: false }.",
        },
      ],
    },
  },
  {
    files: ["tests/**/*.ts"],
    rules: {
      "@typescript-eslint/no-explicit-any": "off",
      "@typescript-eslint/no-non-null-assertion": "off",
      // Fixtures await helpers that are typed as void to keep their ordering explicit.
      "@typescript-eslint/await-thenable": "off",
    },
  },
  {
    files: ["tests/**/*.ts"],
    rules: {
      // Test doubles are fake SDK objects; a single documented double assertion
      // is the cheapest honest way to express that. The response-envelope rule
      // stays on everywhere.
      "no-restricted-syntax": [
        "error",
        {
          selector: "Property[key.name='ok'][value.value=false]",
          message:
            "Host responses carry no failure branch: throw a typed error instead of returning { ok: false }.",
        },
      ],
    },
  },
);
