# Credentials

The index of everything an agent can connect to.

Each row says where a credential lives. It stays there, and a scoped script in `$OWO_HOME/secret-access/` reads it.

- **Where:** the secret's name in its secret store, or a file path.
- **Real access:** what the credential can actually do, checked by reading its grants or scopes.
- **Access:** the login's level on the box - read-only user, sudo or root.
- **Exposure:** who can reach the box - public internet, VPN or private subnet.
- **Env & plane:** environment (`dev` | `staging` | `prod`) plus decision plane (`inspect-status` | `lifecycle-control` | `read-payload` | `admin`); keep status/stop credentials separate from payload-read or admin credentials.
- **Allowed resolver:** the single `$OWO_HOME/secret-access/<script>` allowed to resolve this reference; store references or versioned URIs only — never raw values in config, prompts, or logs.

## Boxes

Connecting: `boxes/connection-guide.md`.

| Box | How to connect | Access | Exposure |
|-----|----------------|--------|----------|

## Databases

| Database | Host | Tunnel through | Where | Real access | Env & plane | Allowed resolver |
|----------|------|----------------|-------|-------------|-------------|------------------|

## APIs

| What | Key scope and limits | Where | Env & plane | Allowed resolver |
|------|----------------------|-------|-------------|------------------|

## Rotation, revocation & environment authority

- **Two-sided rotation & revocation check:** verify both sides before closing — the replacement succeeds on a scoped read-only check AND the retired credential fails with access denied.
- **Environment authority (`RULE-037`):** isolated, scoped `dev` mutations are allowed; `prod` writes require a preview of what changes, what remains cancellable, and persisting effects bound to `(inputs, target, revision)`, with fresh human approval if any change.

## Keys agents never use

Keys that move money, sign releases or give root or owner access, listed so agents know them. A task that needs one goes back to the human.

| What | Where |
|------|-------|
