# Secret access

Agents never see a key. Each way of reaching a secret gets its own scoped script instead.

Scripts live in `$OWO_HOME/secret-access/`, on the machine and outside git, because they name this machine's secrets and hosts.

Reuse first: `ls "$OWO_HOME/secret-access"` and run the script named for your access. Write one only when none is there.

A script loads its key from the secret store or file its row in the credentials index names, makes only the calls its name says, and keeps the key out of all output and logs. Name it for the system, then the access: `<system>-<read|write>-<what>`. Its first comment says what it reaches, and what it can't do.

Done when `ls "$OWO_HOME/secret-access"` lists the script, and running it makes only the calls its name says and prints no key.
