# Credentials

The index of everything an agent can connect to. Each row says where a credential lives - the credential itself stays in AWS or its file, and a scoped script in `~/context/access/` uses it. A "Where" cell holds a location: an AWS secret name or a file path. "Real access" is what the credential can actually do, checked by trying a read.

## Boxes

How to connect to each box is in `boxes/connection-guide.md`.

| Box | How | Access |
|-----|-----|--------|
| `<box-name>` | `<ssm alias>` | `<read-only / read-write / admin>` |

| Account | Manage | Viewer |
|---------|--------|--------|
| `<account>` | `<account>-manage` | `<account>-viewer` |

## Databases

| Database | Host | Where | Real access |
|----------|------|-------|-------------|
| `<database-name>` | `<host>` (tunnel through `<box-name>`, if any) | `<secret location>` | `<read-only / read-write / admin>` |

## RPCs

| What | Where |
|------|-------|
| `<service or network>` (rate limit: `<limit>`) | `<secret location>` |

## APIs

| What | Where |
|------|-------|
| `<what the API is for>` (scope: `<key scope>`) | `<secret location>` |

## Keys that move funds: NEVER use these

Agents never use these keys. They're listed so agents know to stay clear of them.

| What | Where |
|------|-------|
| `<what the key controls>` | `<secret location>` |

## Not here

- `<thing people expect to find here>` - `<where it lives>`
