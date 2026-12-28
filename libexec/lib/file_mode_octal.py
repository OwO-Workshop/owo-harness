#!/usr/bin/env python3
"""Print a file mode as four octal digits (owo-sync --doctor). """

import os
import sys

print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:].zfill(4))
