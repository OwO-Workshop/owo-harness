// Starter ESLint v9 flat-config boundary and confined-wrapper rules (PROG-037, PROG-099, PROG-102).
// Spread into your repo's `eslint.config.mjs` and adjust directory globs to match your layout.

const ioImportMessage =
  "Use an outer `IoAdapter` wrapper and pass plain values into src/critical-path instead of importing raw I/O modules (PROG-099, PROG-102).";

const requireMessage =
  "Use static ESM imports of src/core or a confined wrapper; CommonJS require() hides the boundary (PROG-037, PROG-102).";

const dynamicImportMessage =
  "Use static ESM imports of src/core or a confined wrapper; dynamic import() can escape the unit boundary (PROG-037, PROG-102).";

export default [
  {
    name: "owo/core-stays-dependency-free",
    files: ["src/core/**/*.{js,mjs,cjs,ts,tsx}"],
    rules: {
      "no-restricted-imports": [
        "error",
        {
          patterns: [
            {
              group: [
                "**/features",
                "**/features/**",
                "**/adapters",
                "**/adapters/**",
                "**/ui",
                "**/ui/**",
              ],
              message:
                "Use plain inputs or a `CorePorts` seam wrapper passed into src/core instead of importing outer modules (PROG-037, PROG-102).",
            },
          ],
        },
      ],
      "no-restricted-syntax": [
        "error",
        {
          selector: "CallExpression[callee.name='require']",
          message: requireMessage,
        },
        {
          selector: "ImportExpression",
          message: dynamicImportMessage,
        },
      ],
    },
  },
  {
    name: "owo/features-depend-only-on-core",
    files: ["src/features/**/*.{js,mjs,cjs,ts,tsx}"],
    rules: {
      "no-restricted-imports": [
        "error",
        {
          patterns: [
            {
              group: ["**/features", "**/features/**", "**/adapters", "**/adapters/**"],
              message:
                "Use `src/core` or the shared `CoreSeams` wrapper instead of importing sibling features or adapters directly (PROG-037, PROG-102).",
            },
          ],
        },
      ],
      "no-restricted-syntax": [
        "error",
        {
          selector: "CallExpression[callee.name='require']",
          message: requireMessage,
        },
        {
          selector: "ImportExpression",
          message: dynamicImportMessage,
        },
      ],
    },
  },
  {
    name: "owo/features-no-relative-sibling-escape",
    files: ["src/features/*/*.{js,mjs,cjs,ts,tsx}"],
    rules: {
      "no-restricted-imports": [
        "error",
        {
          patterns: [
            {
              group: ["../*", "../**", "!../../core", "!../../core/**"],
              message:
                "Import `src/core` (../../core) or a confined wrapper; do not reach a sibling feature with a relative ../ path (PROG-037, PROG-102).",
            },
          ],
        },
      ],
    },
  },
  {
    name: "owo/critical-path-stays-pure",
    files: ["src/critical-path/**/*.{js,mjs,cjs,ts,tsx}"],
    rules: {
      "no-restricted-imports": [
        "error",
        {
          paths: [
            "fs",
            "node:fs",
            "fs/promises",
            "node:fs/promises",
            "net",
            "node:net",
            "http",
            "node:http",
            "https",
            "node:https",
            "child_process",
            "node:child_process",
          ].map((name) => ({
            name,
            message: ioImportMessage,
          })),
        },
      ],
      "no-restricted-syntax": [
        "error",
        {
          selector: "CallExpression[callee.object.name='Date'][callee.property.name='now']",
          message:
            "Use the `Clock` wrapper (or pass `nowMs` across a seam) so the critical path stays deterministic (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "NewExpression[callee.name='Date'][arguments.length=0]",
          message:
            "Use the `Clock` wrapper (or pass `nowMs` across a seam) instead of reading the system clock (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.object.name='Math'][callee.property.name='random']",
          message:
            "Use the seeded `Rng` wrapper across a seam so tests replay deterministically (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.name='fetch']",
          message:
            "Use the outer `HttpClient` wrapper and pass parsed inputs into src/critical-path (PROG-099, PROG-102).",
        },
        {
          selector: "MemberExpression[object.name='console']",
          message:
            "Use the outer `Logger` wrapper and return structured results or errors from src/critical-path (PROG-076, PROG-099, PROG-102).",
        },
        {
          selector: "MemberExpression[object.name='process'][property.name='env']",
          message:
            "Read process.env once in startup Config and pass typed values into src/critical-path (PROG-075, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.object.name='process'][callee.property.name='exit']",
          message:
            "Return a typed error to the entry point instead of calling process.exit from src/critical-path (RULE-025, PROG-102).",
        },
        {
          selector: "CallExpression[callee.name='setTimeout']",
          message:
            "Pass a Clock or scheduled delay across a seam; do not call setTimeout inside src/critical-path (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.name='setInterval']",
          message:
            "Pass a Clock or scheduled delay across a seam; do not call setInterval inside src/critical-path (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.object.name='performance'][callee.property.name='now']",
          message:
            "Use the `Clock` wrapper instead of performance.now (or pass monotonic time across a seam) so the critical path stays deterministic (PROG-038, PROG-099, PROG-102).",
        },
        {
          selector: "CallExpression[callee.name='require']",
          message: requireMessage,
        },
        {
          selector: "ImportExpression",
          message: dynamicImportMessage,
        },
      ],
    },
  },
];
