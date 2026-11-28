# Secret access

Agents never see a key. Each secret access pattern gets one scoped script instead, written the first time it's needed and kept in `~/context/secret-access/` - on the machine, outside git, because the scripts name this machine's secrets and hosts.

- It loads its key from AWS or a file, makes only the calls its name says, and never prints or logs the key.
- Its name is the system and the access: `<system>-<read|write>-<what>`.
- Its first comment says what it reaches and what it can't do.

Check: `ls ~/context/secret-access` lists the script, and running it prints the data it reads and no key.
