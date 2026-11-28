# Credentials

The index of everything an agent can connect to.

Each row says where a credential lives. The credential stays in AWS or its file, and a scoped script in `~/context/secret-access/` uses it.

- **Where:** a location - an AWS secret name or a file path.
- **Real access:** what the credential can actually do, checked by trying a read.

## Boxes

How to connect, plus accounts and profiles, is in `boxes/connection-guide.md`.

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

Agents never use these keys. They're listed so agents can recognise them and stay clear.

| What | Where |
|------|-------|

## Not here
