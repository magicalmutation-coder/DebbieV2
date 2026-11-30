"""Archive - zip, list and extract, inside the workspace only.

The Python port of modules\\archive\\archive.psm1. The workspace is the boundary not
because zipping is dangerous but because extraction writes files: "extract this into
../../" must be refused before any bytes are written, and an archive that would write
more than 1 GB or 5000 entries is refused rather than unpacked (a zip bomb).

Same three tool names, same result sentences, same caps. Directory zips are built by
walking the tree rather than with shutil.make_archive, because that helper puts the
folder's own name at the top of every entry while .NET's CreateFromDirectory does not.
"""

import os
import shutil
import sys
import zipfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App

app = App("archive", version="1.1", label="Archive",
          description="Zip a file or folder, list an archive, or extract one - inside the workspace only, with a size cap.")

MAX_EXTRACT_BYTES = 1024 * 1024 * 1024
MAX_ENTRIES = 5000


def workspace():
    root = (app.root or "").strip() or app.data
    return os.path.join(root, "workspace")


def resolve(path, must_exist=False):
    path = str(path or "")
    if not path.strip():
        raise ValueError("a path is required")
    root = os.path.abspath(workspace()).rstrip("\\/")
    full = os.path.abspath(path if os.path.isabs(path) else os.path.join(root, path))
    if full.lower() != root.lower() and not full.lower().startswith((root + os.sep).lower()):
        raise ValueError("path is outside the workspace: " + path)
    if must_exist and not os.path.exists(full):
        raise ValueError("not found: " + path)
    return full


def rel(full):
    root = os.path.abspath(workspace()).rstrip("\\/")
    full = os.path.abspath(full)
    if len(full) <= len(root):
        return ""
    return os.path.relpath(full, root).replace("\\", "/")


def entry_word(n):
    return "entry" if n == 1 else "entries"


@app.tool("zip_create", policy="ask",
          description="Create a .zip in the workspace from a file or a folder. Relative paths start in workspace\\. Reports the entry count and the size written.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": "Destination .zip, relative to workspace\\"},
              "source": {"type": "string", "description": "File or folder to zip, relative to workspace\\"},
          }, "required": ["path", "source"]})
def t_zip_create(args):
    dest_arg = str(args.get("path") or "")
    src_arg = str(args.get("source") or "")
    if not dest_arg.strip() or not src_arg.strip():
        return "zip_create needs path and source"

    try:
        dest = resolve(dest_arg)
        src = resolve(src_arg, must_exist=True)
        parent = os.path.dirname(dest)
        if parent and not os.path.isdir(parent):
            os.makedirs(parent, exist_ok=True)
        if os.path.exists(dest):
            os.remove(dest)

        added = 0
        with zipfile.ZipFile(dest, "w", zipfile.ZIP_DEFLATED) as z:
            if os.path.isdir(src):
                base = os.path.abspath(src)
                for root, dirs, files in os.walk(base):
                    for name in files:
                        full = os.path.join(root, name)
                        arc = os.path.relpath(full, base).replace("\\", "/")
                        z.write(full, arc)
                        added += 1
                    if not files and not dirs:
                        # .NET's CreateFromDirectory keeps an entry for an empty folder.
                        arc = os.path.relpath(root, base).replace("\\", "/") + "/"
                        if arc != "/":
                            z.writestr(zipfile.ZipInfo(arc), b"")
                            added += 1
            else:
                z.write(src, os.path.basename(src))
                added = 1

        size = os.path.getsize(dest)
        return "created %s (%d %s, %d bytes)" % (rel(dest), added, entry_word(added), size)
    except Exception as exc:
        return "zip_create: " + str(exc)


@app.tool("zip_list", policy="allow",
          description="List the entries in a .zip with their uncompressed sizes, and the total. Read-only.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": ".zip file, relative to workspace\\"},
              "limit": {"type": "integer", "description": "Entries to show, default 100"},
          }, "required": ["path"]})
def t_zip_list(args):
    path_arg = str(args.get("path") or "")
    if not path_arg.strip():
        return "zip_list needs path"
    limit = 100
    if args.get("limit"):
        limit = min(500, max(1, int(args.get("limit"))))

    try:
        path = resolve(path_arg, must_exist=True)
        with zipfile.ZipFile(path, "r") as z:
            entries = z.infolist()
            total = sum(int(e.file_size) for e in entries)
            out = ["%s: %d %s, %s bytes uncompressed" % (
                rel(path), len(entries), entry_word(len(entries)), format(total, ","))]
            shown = 0
            for e in sorted(entries, key=lambda x: x.filename):
                shown += 1
                if shown > limit:
                    out.append("... %d more" % (len(entries) - limit))
                    break
                out.append("  %12s  %s" % (format(int(e.file_size), ","), e.filename))
            return "\n".join(out)
    except Exception as exc:
        return "zip_list: " + str(exc)


@app.tool("zip_extract", policy="ask",
          description="Extract a .zip into the workspace, all of it or one named entry. Refuses an archive that would write more than 1 GB or 5000 entries, and never writes outside the workspace.",
          parameters={"type": "object", "properties": {
              "path": {"type": "string", "description": ".zip file, relative to workspace\\"},
              "to": {"type": "string", "description": "Destination folder, default workspace\\<zip name>"},
              "entry": {"type": "string", "description": "One entry to extract, optional"},
          }, "required": ["path"]})
def t_zip_extract(args):
    path_arg = str(args.get("path") or "")
    to_arg = str(args.get("to") or "")
    entry = str(args.get("entry") or "")
    if not path_arg.strip():
        return "zip_extract needs path"

    try:
        path = resolve(path_arg, must_exist=True)
        if not to_arg.strip():
            to_arg = os.path.splitext(os.path.basename(path))[0]
        dest = resolve(to_arg)
        if not os.path.isdir(dest):
            os.makedirs(dest, exist_ok=True)

        with zipfile.ZipFile(path, "r") as z:
            all_entries = z.infolist()
            if len(all_entries) > MAX_ENTRIES:
                return ("zip_extract: the archive has %d entries (limit %d) - refusing to unpack it"
                        % (len(all_entries), MAX_ENTRIES))
            total = sum(int(e.file_size) for e in all_entries)
            if total > MAX_EXTRACT_BYTES:
                return ("zip_extract: the archive would write %.2f GB (limit 1 GB) - refusing to unpack it"
                        % (total / float(MAX_EXTRACT_BYTES)))

            wanted = all_entries
            if entry.strip():
                hit = [e for e in all_entries if e.filename == entry or e.filename == entry.replace("\\", "/")]
                if not hit:
                    return "zip_extract: no entry called " + entry
                wanted = hit

            dest_root = os.path.abspath(dest).rstrip("\\/")
            written = 0
            for e in wanted:
                if not e.filename or e.filename.endswith("/"):
                    continue          # directory entry
                target = os.path.abspath(os.path.join(dest, e.filename))
                if not target.lower().startswith((dest_root + os.sep).lower()):
                    return ("zip_extract: entry %s would be written outside the destination - refusing the whole archive"
                            % e.filename)
                parent = os.path.dirname(target)
                if parent and not os.path.isdir(parent):
                    os.makedirs(parent, exist_ok=True)
                with z.open(e, "r") as src, open(target, "wb") as out:
                    shutil.copyfileobj(src, out)
                written += 1
            return "extracted %d file(s) to %s" % (written, rel(dest))
    except Exception as exc:
        return "zip_extract: " + str(exc)


if __name__ == "__main__":
    app.serve()
