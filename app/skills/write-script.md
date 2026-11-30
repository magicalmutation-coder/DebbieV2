# Write a small script

Turn a plain-language request into a PowerShell script in the workspace.

1. Restate the requirement in one line before writing anything.
2. Write the script with `fs_write`, with a short comment header explaining inputs
   and outputs.
3. Run it with `shell` using harmless arguments, and paste the real output.
4. If it fails, read the error and fix it. Do not claim success without output.
