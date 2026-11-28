# Connection guide

How to reach every box. This is a template - fill each section from the real setup, and delete each *Fill:* line once its section is done.

**Rules for whoever fills it in**
- Names, hosts, account IDs, instance IDs and profile names belong here. Keys, passwords and tokens live in AWS or a file, reached through a scoped script in `~/context/access/`.
- Run every command you write down, read-only, before it goes in.

## 1. One-time setup

*Fill:* each step in order, with its command - install the prerequisites, get the connection helper (e.g. `ssm`) and the AWS config, install them, and the one command that proves it all works.

## 2. Boxes

| Alias | Box | Account | Profile | Instance ID | IPs | Exposure |
|-------|-----|---------|---------|-------------|-----|----------|

*Fill:* one row per box. Then:
- **Shell aliases:** the line to add to `~/.zshrc` for each box.
- **Profiles:** which profile works on which account.

| Account | `<account>-manage` | `<account>-viewer` |
|---------|--------------------|--------------------|

- **What each profile can do:**

| Action | `-manage` | `-viewer` |
|--------|-----------|-----------|

## 3. Monitoring

*Fill:* where each box's logs, metrics and dashboards live, and how to read them.

## 4. Beyond a shell

*Fill:* with a working command for each:
- A port tunnel (local port → box port), for reaching a database behind a box.
- Copying files to and from a box.
- Running a single command on a box without opening a shell.
- The helper's gotchas.

## 5. Troubleshooting

| Symptom | Fix |
|---------|-----|

*Fill:* one row per error someone has hit, with the fix that worked.
