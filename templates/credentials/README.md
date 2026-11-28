# Credentials

The index of everything an agent can connect to. Each row says where a credential lives - the credential itself stays in AWS or its file, and a scoped script in `~/context/access/` uses it. This is a template - fill each table from the real setup, and delete each *Fill:* line once its section is done.

**Rules for whoever fills it in**
- A "Where" cell holds a location: an AWS secret name or a file path. Keys, passwords and tokens stay there.
- "Real access" says what the credential can actually do (read-only, read-write, admin), checked by trying a read, never assumed from its name.

## Boxes

| Box | How | Access |
|-----|-----|--------|

| Account | Manage | Viewer |
|---------|--------|--------|

*Fill:* one row per box and per AWS account. How to connect lives in the connection guide - link to it, don't repeat it.

## Databases

| Database | Host | Where | Real access |
|----------|------|-------|-------------|

*Fill:* one row per database. Note any that are only reachable through a tunnel, and name the box.

## RPCs

| What | Where |
|------|-------|

*Fill:* one row per endpoint: the service or network it reaches, and any rate limit worth knowing.

## APIs

| What | Where |
|------|-------|

*Fill:* one row per API key: what the API is for, and the scope of the key.

## Keys that move funds: NEVER use these

| What | Where |
|------|-------|

*Fill:* every key that can move funds, so agents know to stay clear of it. Agents never use them.

## Not here

*Fill:* things people expect to find in this file that live somewhere else, and where.
