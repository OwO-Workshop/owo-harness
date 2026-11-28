# Credentials

The index of everything an agent can connect to.

Each row says where a credential lives. The credential stays there, and a scoped script in `~/context/secret-access/` reads it.

- **Where:** an AWS secret name or a file path.
- **Real access:** what the credential can actually do, checked by trying a read.

## Boxes

Connecting, accounts and profiles: `boxes/connection-guide.md`.

| Box | How | Access |
|-----|-----|--------|

## Databases

| Database | Host | Tunnel through | Where | Real access |
|----------|------|----------------|-------|-------------|

## RPCs

| What | Rate limit | Where |
|------|------------|-------|

## APIs

| What | Key scope | Where |
|------|-----------|-------|

## Keys that move funds

Listed so agents recognise them. Agents never use these keys - a task that needs one goes back to the human.

| What | Where |
|------|-------|

## Not here

What people expect to find in this file that lives somewhere else, and where.
