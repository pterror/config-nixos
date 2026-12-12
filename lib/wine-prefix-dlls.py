"""Install native D3D DLLs and their overrides, and set user registry values,
in a Wine prefix.

Usage: wine-prefix-dlls SPEC_JSON PREFIX

Per managed DLL: absent or Wine builtin -> install ours; ours (current or
installed by an earlier generation, per the prefix's manifest) -> install the
current copy if it differs; anything else -> error. Per override: absent ->
add "native"; "native" -> nothing; anything else -> error.

Per registry value in the spec (a string value in user.reg): absent -> set it
and record it in the prefix's registry manifest; already the wanted value ->
nothing; a value an earlier generation set (per the manifest) -> replace it;
anything else -> error. A recorded value the spec no longer has is removed if
it still holds what was recorded, else left alone; either way it is no longer
recorded.

Everything is checked before anything is written.
"""

import fcntl
import hashlib
import json
import os
import re
import sys
import tempfile
import time

BUILTIN_SIGNATURE = b"Wine builtin DLL"
MANIFEST = ".nixos-managed-dlls"
# A manifest entry is only ever written once its file holds that content.
# The pending entry records an install in flight, so an interruption between
# the file's rename and the manifest update is resolved on the next run.
PENDING = ".nixos-managed-dlls.pending"
OVERRIDES_SECTION = "Software\\\\Wine\\\\DllOverrides"
# JSON list of {"key", "name", "value"}: the user.reg values this config set.
# A value is recorded before it is written (alongside the one it replaces) and
# dropped only after it is removed, so an interruption leaves at most extra
# records, which the next run drops.
REGISTRY_MANIFEST = ".nixos-managed-registry"


class Failure(Exception):
    pass


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def write_atomic(path, data, mode):
    d = os.path.dirname(path)
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".nixos-tmp-")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            f.flush()
            os.fchmod(f.fileno(), mode)
            os.fsync(f.fileno())
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except FileNotFoundError:
            pass
        raise
    dfd = os.open(d, os.O_RDONLY | os.O_DIRECTORY)
    try:
        os.fsync(dfd)
    finally:
        os.close(dfd)


def read_entries(path):
    """Return set of (sha256, relpath) from a manifest-format file."""
    entries = set()
    try:
        with open(path) as f:
            for line in f:
                line = line.rstrip("\n")
                if not line:
                    continue
                digest, _, rel = line.partition(" ")
                if not re.fullmatch(r"[0-9a-f]{64}", digest) or not rel:
                    raise Failure(f"{path}: malformed line {line!r}")
                entries.add((digest, rel))
    except FileNotFoundError:
        pass
    return entries


def format_entries(entries):
    return "".join(f"{d} {r}\n" for d, r in sorted(entries)).encode()


def wineserver_lock(prefix):
    """Take the prefix's wineserver lock, or fail if a wineserver holds it.

    Mirrors wine's server/request.c: the server dir is
    /tmp/.wine-UID/server-DEV-INO (DEV/INO of the prefix, lowercase hex) and
    a running wineserver holds a POSIX write lock on byte 0 of its "lock"
    file. While we hold it, no wineserver can start for this prefix.
    """
    st = os.stat(prefix)
    base = f"/tmp/.wine-{os.getuid()}"
    server_dir = f"{base}/server-{st.st_dev:x}-{st.st_ino:x}"
    for d in (base, server_dir):
        try:
            os.mkdir(d, 0o700)
        except FileExistsError:
            pass
        dst = os.lstat(d)
        if (not os.path.isdir(d) or dst.st_uid != os.getuid()
                or dst.st_mode & 0o077):
            raise Failure(f"{d}: not a private directory owned by uid "
                          f"{os.getuid()}")
    lock_path = f"{server_dir}/lock"
    fd = os.open(lock_path, os.O_CREAT | os.O_WRONLY, 0o600)
    try:
        fcntl.lockf(fd, fcntl.LOCK_EX | fcntl.LOCK_NB, 1, 0)
    except OSError:
        os.close(fd)
        raise Failure(f"wineserver for prefix {prefix} is running "
                      f"({lock_path} is locked); exit it "
                      f"(WINEPREFIX={prefix} wineserver -k) and switch again")
    return fd


def reg_quote(s):
    """A string as user.reg writes it, quotes included (printable ASCII)."""
    if not all(" " <= c <= "~" for c in s):
        raise Failure(f"{s!r}: only printable ASCII is supported")
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'


def parse_section(lines, section):
    """Locate a section by its escaped key name, as in user.reg headers.

    Returns (header index or None, end index, {lowercased name: (index, raw
    value)}).
    """
    header = None
    header_re = re.compile(r"^\[(.*)\](?: \d+)?$")
    for i, line in enumerate(lines):
        m = header_re.match(line)
        if m and m.group(1).lower() == section.lower():
            header = i
            break
    if header is None:
        return None, len(lines), {}
    values = {}
    value_re = re.compile(r'^"((?:[^"\\]|\\.)*)"=(.*)$')
    end = header + 1
    while end < len(lines) and not lines[end].startswith("["):
        m = value_re.match(lines[end])
        if m:
            values[m.group(1).lower()] = (end, m.group(2))
        end += 1
    while end > header + 1 and lines[end - 1] == "":
        end -= 1
    return header, end, values


def add_values(lines, section, new):
    """Append value lines to a section, creating it if absent."""
    header, end, _ = parse_section(lines, section)
    if header is None:
        now = time.time()
        filetime = int(now * 10_000_000) + 116444736000000000
        if lines and lines[-1] == "":
            lines.pop()
        lines += ["", f"[{section}] {int(now)}", f"#time={filetime:x}"] \
            + new + [""]
    else:
        lines[end:end] = new


def read_registry_manifest(path):
    try:
        with open(path) as f:
            entries = json.load(f)
    except FileNotFoundError:
        return []
    if not isinstance(entries, list) or not all(
            isinstance(e, dict) and set(e) == {"key", "name", "value"}
            and all(isinstance(v, str) for v in e.values())
            for e in entries):
        raise Failure(f"{path}: malformed")
    return entries


def write_registry_manifest(path, entries):
    write_atomic(path, (json.dumps(entries, indent=1) + "\n").encode(), 0o644)


def value_id(v):
    return (v["key"].lower(), v["name"].lower())


def find_value(lines, v):
    """(line index, raw value) of value v["name"] of key v["key"], or None."""
    _, _, values = parse_section(lines, v["key"].replace("\\", "\\\\"))
    return values.get(reg_quote(v["name"])[1:-1].lower())


def plan_registry(lines, wanted, recorded, user_reg, errors):
    """Decide the registry value changes.

    Returns (values to set, recorded values to remove, recorded values to
    keep recording).
    """
    ours, by_id = {}, {}
    for v in recorded:
        ours.setdefault(value_id(v), set()).add(reg_quote(v["value"]))
        by_id.setdefault(value_id(v), v)
    to_set, keep = [], []
    for v in wanted:
        found = find_value(lines, v)
        cur = found and found[1]
        mine = cur in ours.get(value_id(v), ())
        if cur == reg_quote(v["value"]):
            if mine:
                keep.append(v)
        elif cur is None or mine:
            to_set.append(v)
        else:
            errors.append(f"{user_reg}: [{v['key']}] {reg_quote(v['name'])} "
                          f"is {cur}, not {reg_quote(v['value'])}; "
                          f"not changing it")
    to_remove = []
    for vid in ours.keys() - {value_id(v) for v in wanted}:
        found = find_value(lines, by_id[vid])
        if found and found[1] in ours[vid]:
            to_remove.append(by_id[vid])
    return to_set, to_remove, keep


def set_value(lines, v):
    line = f"{reg_quote(v['name'])}={reg_quote(v['value'])}"
    found = find_value(lines, v)
    if found:
        lines[found[0]] = line
    else:
        add_values(lines, v["key"].replace("\\", "\\\\"), [line])


def remove_value(lines, v):
    del lines[find_value(lines, v)[0]]


def main():
    spec_path, prefix = sys.argv[1], sys.argv[2]
    with open(spec_path) as f:
        spec = json.load(f)

    windows = os.path.join(prefix, "drive_c", "windows")
    user_reg = os.path.join(prefix, "user.reg")
    for p in (prefix, user_reg, os.path.join(windows, "system32"),
              os.path.join(windows, "syswow64")):
        if not os.path.exists(p):
            raise Failure(f"prefix {prefix}: {p} does not exist")

    lock_fd = wineserver_lock(prefix)
    try:
        run(spec, prefix, windows, user_reg)
    finally:
        os.close(lock_fd)


def run(spec, prefix, windows, user_reg):
    manifest_path = os.path.join(prefix, MANIFEST)
    pending_path = os.path.join(prefix, PENDING)
    manifest = read_entries(manifest_path)

    if os.path.exists(pending_path):
        for digest, rel in read_entries(pending_path):
            p = os.path.join(prefix, rel)
            if os.path.isfile(p) and sha256_file(p) == digest:
                manifest.add((digest, rel))
        write_atomic(manifest_path, format_entries(manifest), 0o644)
        os.unlink(pending_path)

    installs = []
    errors = []
    for dll in spec["dlls"]:
        rel = os.path.relpath(os.path.join(windows, dll["dir"], dll["name"]),
                              prefix)
        dest = os.path.join(prefix, rel)
        src_digest = sha256_file(dll["src"])
        if os.path.lexists(dest):
            if not os.path.isfile(dest) or os.path.islink(dest):
                errors.append(f"{dest}: not a regular file")
                continue
            digest = sha256_file(dest)
            if digest == src_digest:
                manifest.add((digest, rel))
                continue
            with open(dest, "rb") as f:
                builtin = BUILTIN_SIGNATURE in f.read()
            if (digest, rel) not in manifest and not builtin:
                errors.append(f"{dest}: neither a Wine builtin nor a DLL "
                              f"this config installed; not overwriting")
                continue
        installs.append((dll["src"], dest, rel, src_digest))

    with open(user_reg, "rb") as f:
        reg_bytes = f.read()
    # latin-1 round-trips arbitrary bytes unchanged.
    lines = reg_bytes.decode("latin-1").split("\n")
    _, _, values = parse_section(lines, OVERRIDES_SECTION)
    missing = []
    for name in spec["overrides"]:
        found = [(n, values[n.lower()]) for n in (name, "*" + name)
                 if n.lower() in values]
        if not found:
            missing.append(name)
        for n, (_, raw) in found:
            if raw != '"native"':
                errors.append(f"{user_reg}: [{OVERRIDES_SECTION}] \"{n}\" "
                              f"is {raw}, not \"native\"; not changing it")

    registry_manifest_path = os.path.join(prefix, REGISTRY_MANIFEST)
    recorded = read_registry_manifest(registry_manifest_path)
    to_set, to_remove, keep = plan_registry(
        lines, spec.get("values", []), recorded, user_reg, errors)

    if errors:
        raise Failure(f"prefix {prefix}:\n  " + "\n  ".join(errors))

    write_atomic(manifest_path, format_entries(manifest), 0o644)

    for src, dest, rel, digest in installs:
        write_atomic(pending_path, format_entries({(digest, rel)}), 0o644)
        with open(src, "rb") as f:
            write_atomic(dest, f.read(), 0o644)
        manifest.add((digest, rel))
        write_atomic(manifest_path, format_entries(manifest), 0o644)
        os.unlink(pending_path)
        print(f"{prefix}: installed {rel}")

    if missing or to_set or to_remove:
        if missing:
            add_values(lines, OVERRIDES_SECTION,
                       [f'"*{name}"="native"' for name in missing])
        for v in to_set:
            set_value(lines, v)
        for v in to_remove:
            remove_value(lines, v)
        if to_set:
            write_registry_manifest(registry_manifest_path,
                                    recorded + to_set)
        st = os.stat(user_reg)
        write_atomic(user_reg, "\n".join(lines).encode("latin-1"),
                     st.st_mode & 0o777)
        for name in missing:
            print(f"{prefix}: added override *{name}=native")
        for v in to_set:
            print(f"{prefix}: set [{v['key']}] {v['name']}={v['value']}")
        for v in to_remove:
            print(f"{prefix}: removed [{v['key']}] {v['name']}")
    if keep + to_set != recorded:
        write_registry_manifest(registry_manifest_path, keep + to_set)


try:
    main()
except Failure as e:
    print(f"wine-prefix-dlls: error: {e}", file=sys.stderr)
    sys.exit(1)
