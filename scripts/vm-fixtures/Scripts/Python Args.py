#!/usr/bin/env python3
import subprocess, sys
subprocess.run(["/usr/bin/pbcopy"], input="|".join(["python"] + sys.argv[1:]).encode(), check=True)
