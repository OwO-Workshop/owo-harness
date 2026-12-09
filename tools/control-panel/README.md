# control-panel

A local server and an agent CLI that let a coding agent drive a control panel in the browser. The agent writes events with `say` and `ask`; the page shows them and sends back answers and instructions, which the agent reads with `ask` and `inbox`. One Rust binary, standard library only, no dependencies. macOS and Linux.

The server binds `127.0.0.1` only. Every data request needs the token `serve` makes, and a browser `Origin` other than the server's own is refused, so no other site can read or post.

## Commands

Every command takes `--state DIR`, the state folder, which defaults to `$OWO_HOME/cache/control-panel/`. Each prints one JSON line on stdout.

| Command | Does |
|---|---|
| `serve [--port N] [--web DIR] [--route panel\|doctor\|update\|install] [--no-browser]` | Runs the server in the foreground and opens the panel as an OwO Mux webview session (`owo ui harness`) when Mux is live, else in the default browser, unless `--no-browser`. Refuses if a server already runs on this state folder. Starts with an empty event log, `answers/` and `inbox/`. `--port` defaults to a free one, `--web` to `$OWO_HOME/harness/tools/control-panel/web`, `--route` to `panel` (the URL's `#` part). Its first line is `{"url", "port", "state"}` |
| `say '<event json>'` | Appends one event to the log. Prints `{"ok": true, "seq": N}`, the event's place in the log |
| `ask <id> '<question json>' [--timeout SECONDS]` | Appends the question unchanged, waits for its answer and prints it. The JSON is the whole event and must hold `"id":"<id>"` exactly |
| `inbox [--timeout SECONDS]` | Waits for the next instruction from the page, prints it and moves it to `inbox/done/` |
| `status` | Prints `{"running": bool, "url": ...}` |
| `stop` | Stops the server. Prints `{"stopped": true}` |

Examples:

    control-panel serve --route doctor
    control-panel say '{"type":"log","area":"rules","level":"info","text":"Copied 12 rules"}'
    control-panel ask q1 '{"type":"question","id":"q1","area":"machine","prompt":"Go?","kind":"confirm","options":[{"value":"yes","label":"Yes"}],"default":"yes","blocking":true}'
    control-panel inbox --timeout 600
    control-panel status
    control-panel stop

An agent's loop: `serve` in the background, `say` what it finds, `inbox` for the next instruction, do the work with `say` for steps and logs, then `say` the area's `panel` with the result.

An event is one line, at most 64 KB, and a single JSON object; anything else is refused with `bad_event`.

### Exit codes

| Code | When | stdout |
|---|---|---|
| 0 | it worked | the result |
| 1 | any other failure: a server already running, none to stop, I/O | `{"error": "already_running" \| "not_running" \| "io", "message"}` |
| 2 | a bad argument or event | `{"error": "usage" \| "bad_event", "message"}` |
| 3 | `ask` or `inbox` timed out | `{"error": "timeout", "seconds": N}` |

## HTTP

The page's URL is `http://127.0.0.1:<port>/?t=<token>#<route>`. The token is 32 hex characters from `/dev/urandom`, new each `serve`. The page sends it as the header `X-Control-Panel-Token` on every request after the page itself.

| Request | Does |
|---|---|
| `GET /?t=<token>` | `index.html` from the web folder |
| `GET /<file>` | a file from the web folder, no token needed. Names are `[A-Za-z0-9._-]` segments that don't start with `.`; nothing outside the folder, symlinks included |
| `GET /events?after=N` | `{"events": [...], "next": M}`: the log's events from index `N`. Token needed |
| `POST /answer?id=<id>` | The body is the whole `answer` event. It's added to the log and written to `answers/<id>.json` for `ask`. Token needed |
| `POST /instruction` | The body is the whole `instruction` event. It's added to the log and written to `inbox/<seq>.json` for `inbox`. Token needed |

A wrong token or a foreign `Origin` gets `403` and `{"error": "forbidden"}`. A body over 64 KB gets `413`; one that isn't a single JSON object on one line gets `400`. No CORS headers are sent.

The state folder holds `server.json` (`{"pid", "port", "token", "url"}`, mode 600), `server.lock` (held while `serve` runs), `events.jsonl`, `answers/` and `inbox/`.

## Events

The page reads and writes these. Every event is one JSON object with a `type`. Agent to browser, with `say` or `ask`:

| Type | Fields |
|---|---|
| `hello` | `machine`, `harness`, `harnessVersion`, `flow` (`install`, `update`, `panel` or `doctor`), optional `from: "install"` when the panel opens straight after an install. A new `hello` starts a new flow: the page keeps panels, Left for you, open questions and answers, and clears the last flow's steps, logs, diffs, errors, instructions and `done` |
| `settings` | `items: [{key, label, value, source, how, editable, multi, options}]`, optional `merge`. `source` is `found`, `saved`, `default`, `reply` or `you`; `how` says how it was found. `options: [{value, label, detail, disabled}]` is what the agent found to pick from, `disabled` for one that's shown but can't be picked (a harness that isn't installed). `multi: true` means `value` is the picked option values, space-joined. With no `options` a setting shows as plain text |
| `crawl` | `deletes: [{path, size, what}]`, `keeps: [{path, why}]`, `backup: {path, size}` |
| `question` | `id`, `area`, `prompt`, `kind` (`choice`, `confirm`, `text`, `multi`), `options: [{value, label, detail}]`, `default`, `context`, `blocking` |
| `step` | `id`, `area`, `title`, `status` (`queued`, `running`, `done`, `failed`, `skipped`), `detail`, `check: [{part, result, output}]` with `result` `pass`, `fail` or `unverified` |
| `log` | `area`, `level` (`info`, `warn`, `you`), `text` |
| `diff` | `title`, `upstream` (`true` on an update's upstream changes), `items: [{path, area, change, before, after}]`, `change` one of `create`, `modify`, `delete`, `backup`, `link` |
| `leftForYou` | `items: [{what, command, why, done}]` |
| `error` | `step`, `area`, `message`, `fix` |
| `done` | `summary`, `checks: [{name, ok}]`, `ok` is `true`, `false` or `null` for unverified |
| `panel` | `area`, `title`, `summary`, `status` (`ok`, `failed`, `unverified`, `idle`), `items: [{id, label, detail, removable, kept, finding, value, multi, options}]`, `about`. Creates or replaces that area's panel, at any time. An item with `options` (same shape as a setting's) is an editable value: picking one, or Other, sends a Run of `Set <id> to <value>` |

`area` names the panel an event belongs to: `context`, `machine`, `repos`, `rules`, `skills`, `packs`, `hooks`, `tools`, `left`, or a new one, which gets its own tile. An event with no `area` shows in the banner only. On an item, `removable` means a run may delete or replace it, `kept` that the human ticked keep, `finding` that Doctor flagged it.

Browser to agent, posted by the page; both land in the same log, so the page folds them too:

| Type | Fields |
|---|---|
| `answer` | `id`, `value`, optional `note`: context the human added to the decision. `multi` answers are arrays of option values; `choice` and `confirm` answers are an option's `value`; `text` answers are strings |
| `instruction` | `area`, `text`, `keep: [item ids]`, `run`. Run sends `run: true`; a stepper screen's Notes box sends `run: false`, a note the agent takes on board without starting a run |

A panel shows its run (an instruction with `run: true`) as going from the `instruction` until the agent's steps for that area after it finish, or, if it sends no steps, until it sends the area's `panel` back.

## Build

    cargo build --release --manifest-path "$OWO_HOME/harness/tools/control-panel/Cargo.toml"

`cargo test` runs the unit tests, the check that keeps `src/guard.rs` free of I/O, and end-to-end tests that start real servers in temp folders.

## Install

No Rust toolchain on Apple Silicon? `brew install OwO-Workshop/owo/control-panel` installs `libexec/control-panel` off `$PATH` (`tools/homebrew/README.md`) for invocation via `owo ui harness`; `brew uninstall control-panel` removes it. Its page is in `$(brew --prefix)/share/control-panel/web`, so pass that to `serve --web` when there's no harness clone.

From source: `cargo build --release --manifest-path "$OWO_HOME/harness/tools/control-panel/Cargo.toml" --locked`.

## Uninstall

    brew uninstall control-panel

## Check

    "$(brew --prefix)/opt/control-panel/libexec/control-panel" --state "$(mktemp -d)" status

prints:

    {"running":false,"url":null}

## Layout

| File | What |
|---|---|
| `src/guard.rs` | the critical path, pure functions only: token compare, origin, id, static path, body size, event shape, and `route`, which decides every request |
| `src/server.rs` | the HTTP server: reads a request, asks `guard::route`, serves it |
| `src/store.rs` | the state folder: the locked event log, answer and inbox files, `server.json` |
| `src/main.rs` | the commands |
| `tests/guard_isolation.rs` | fails if `guard.rs` imports beyond `std::path::Path` or names I/O, the clock or logging |
| `tests/server.rs` | end to end through the binary |
