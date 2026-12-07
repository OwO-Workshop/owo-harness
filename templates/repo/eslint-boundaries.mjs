// Starter ESLint v9 flat-config boundary rules (PROG-037, PROG-099).
// Spread into your repo's `eslint.config.mjs` and adjust directory globs to match your layout.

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
                "Keep src/core dependency-free; pass data or callbacks in from the caller across a seam (PROG-037).",
            },
          ],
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
                "Depend only on src/core or a shared seam interface; route cross-unit calls through the boundary (PROG-037).",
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
            message:
              "Move I/O to the outer shell and pass plain values into src/critical-path (PROG-099).",
          })),
        },
      ],
      "no-restricted-syntax": [
        "error",
        {
          selector: "CallExpression[callee.object.name='Date'][callee.property.name='now']",
          message:
            "Pass wall-clock time (`nowMs`) in as an argument so the critical path stays deterministic (PROG-038, PROG-099).",
        },
        {
          selector: "NewExpression[callee.name='Date'][arguments.length=0]",
          message:
            "Pass wall-clock time (`nowMs`) in as an argument instead of reading the system clock (PROG-038, PROG-099).",
        },
        {
          selector: "CallExpression[callee.object.name='Math'][callee.property.name='random']",
          message:
            "Pass a seeded PRNG or random value across a seam so tests replay deterministically (PROG-038, PROG-099).",
        },
        {
          selector: "CallExpression[callee.name='fetch']",
          message:
            "Perform network requests in an outer adapter and pass parsed inputs into src/critical-path (PROG-099).",
        },
        {
          selector: "MemberExpression[object.name='console']",
          message:
            "Return structured results or errors to the outer shell and log from there (PROG-076, PROG-099).",
        },
      ],
    },
  },
];
