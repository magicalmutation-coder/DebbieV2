# Review the workspace

Look at what is in the workspace and report anything that looks wrong.

1. `fs_list` the workspace root.
2. For every text file, `fs_read` it and look for: leftover TODO/FIXME markers,
   obvious secrets (long hex strings, `key=`, `token=`), files that are clearly
   temporary or duplicated.
3. Group what you find by severity and list the paths.

Do not change anything unless you are asked to.
