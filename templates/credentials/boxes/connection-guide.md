# Connection guide

How to reach every box. Names, hosts, account IDs, instance IDs and profile names live here. Keys, passwords and tokens live in AWS or a file, reached through a scoped script in `~/context/access/`.

## 1. One-time setup

1. Prerequisites: `<install command>`
2. The connection helper (e.g. `ssm`) and the AWS config: `<install command>`
3. Proof it all works: `<check command>`

## 2. Boxes

| Alias | Box | Account | Profile | Instance ID | IPs | Exposure |
|-------|-----|---------|---------|-------------|-----|----------|
| `<alias>` | `<box-name>` | `<account>` | `<profile>` | `<instance-id>` | `<ips>` | `<public / private>` |

- **Shell aliases:** `alias <alias>='<connect command>'`, in `~/.zshrc`.
- **Profiles:**

| Account | `<account>-manage` | `<account>-viewer` |
|---------|--------------------|--------------------|
| `<account>` | `<boxes it reaches>` | `<boxes it reaches>` |

- **What each profile can do:**

| Action | `-manage` | `-viewer` |
|--------|-----------|-----------|
| `<action>` | `<yes / no>` | `<yes / no>` |

## 3. Monitoring

| Box | Logs | Metrics | Dashboards |
|-----|------|---------|------------|
| `<box-name>` | `<where / command>` | `<where>` | `<url>` |

## 4. Beyond a shell

- **Port tunnel** (local port → box port, for a database behind a box): `<command>`
- **Copy files** to and from a box: `<command>`
- **One command** on a box, no shell: `<command>`
- **Gotchas:** `<gotcha>`

## 5. Troubleshooting

| Symptom | Fix |
|---------|-----|
| `<error someone hit>` | `<fix that worked>` |
