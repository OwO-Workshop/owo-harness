# Secret access

Agents never see a key. Each way of reaching a secret gets its own scoped script instead.

- **Where it lives:** `~/context/secret-access/`, on the machine and outside git - the scripts name this machine's secrets and hosts.
- **Reuse first:** `ls ~/context/secret-access` and run the script named for your access. Write one only when none is there.
- **What it does:** loads its key from AWS or a file, makes only the calls its name says, and keeps the key out of all output and logs.
- **Its name:** the system, then the access - `<system>-<read|write>-<what>`.
- **Its first comment:** what it reaches, and what it can't do.

Done when `ls ~/context/secret-access` lists the script, and running it makes only the calls its name says and prints no key.
