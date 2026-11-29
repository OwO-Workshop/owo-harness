# Credentials

The index of everything an agent can connect to.

Each row says where a credential lives. The credential stays there, and a scoped script in `~/context/secret-access/` reads it.

- **Where:** the secret's name in its secret store, or a file path.
- **Real access:** what the credential can actually do, checked by trying a read.

## Boxes

Connecting: `boxes/connection-guide.md`.

| Box | How to connect | Access | Exposure |
|-----|----------------|--------|----------|

## Databases

| Database | Host | Tunnel through | Where | Real access |
|----------|------|----------------|-------|-------------|

## APIs

| What | Key scope and limits | Where |
|------|----------------------|-------|

## Keys agents never use

Keys that move money, sign releases or give root or owner access, listed so agents recognise them. A task that needs one goes back to the human.

| What | Where |
|------|-------|
