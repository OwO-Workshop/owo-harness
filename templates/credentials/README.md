# Credentials

The index of everything an agent can connect to. Each row says where a credential lives - the credential itself stays in AWS or its file, and a scoped script in `~/context/secret-access/` uses it. A "Where" cell holds a location: an AWS secret name or a file path. "Real access" is what the credential can actually do, checked by trying a read.

## Boxes

How to connect to each box is in `boxes/connection-guide.md`.

| Box | How | Access |
|-----|-----|--------|

| Account | Manage profile | Viewer profile |
|---------|----------------|----------------|

## Databases

| Database | Host | Tunnel through | Where | Real access |
|----------|------|----------------|-------|-------------|

## RPCs

| What | Rate limit | Where |
|------|------------|-------|

## APIs

| What | Key scope | Where |
|------|-----------|-------|

## Keys that move funds: NEVER use these

Agents never use these keys. They're listed so agents know to stay clear of them.

| What | Where |
|------|-------|

## Not here

