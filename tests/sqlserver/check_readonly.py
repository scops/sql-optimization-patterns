#!/usr/bin/env python3
"""Static read-only check for scripts/sqlserver/*.sql.

Strips comments and string literals (so documentation text such as
'UPDATE STATISTICS' inside a note does not count), but DOES inspect the body of
every literal passed to sp_executesql, because that is executable SQL.
Fails if any write/DDL/administrative keyword remains, if EXEC is used for
anything other than sys.sp_executesql, or if SET is used for anything other
than the session options the scripts are allowed to set.

Usage: python3 -I check_readonly.py <file.sql> [...]
"""
import re
import sys

FORBIDDEN = {
    "INSERT", "UPDATE", "DELETE", "MERGE", "CREATE", "ALTER", "DROP", "TRUNCATE",
    "GRANT", "REVOKE", "DENY", "DBCC", "BACKUP", "RESTORE", "KILL", "SHUTDOWN",
    "RECONFIGURE", "INTO", "BULK", "OPENROWSET", "OPENDATASOURCE", "OPENQUERY",
    "WRITETEXT", "UPDATETEXT", "USE", "WAITFOR",
}
ALLOWED_SET = re.compile(
    r"\bSET\s+(NOCOUNT\s+ON|QUOTED_IDENTIFIER\s+ON|LOCK_TIMEOUT\s+\d+|TRANSACTION\s+ISOLATION\s+LEVEL\s+READ\s+UNCOMMITTED)\b",
    re.I,
)


def strip(sql):
    """Return code with comments removed and literals blanked, plus the bodies
    of literals that are arguments of sp_executesql (quotes un-doubled)."""
    out, dynamic, i, n = [], [], 0, len(sql)
    while i < n:
        if sql.startswith("--", i):
            j = sql.find("\n", i)
            i = n if j == -1 else j
        elif sql.startswith("/*", i):
            j = sql.find("*/", i + 2)
            i = n if j == -1 else j + 2
        elif sql[i] == "'":
            j, buf = i + 1, []
            while j < n:
                if sql[j] == "'":
                    if j + 1 < n and sql[j + 1] == "'":
                        buf.append("'")
                        j += 2
                        continue
                    break
                buf.append(sql[j])
                j += 1
            prefix = "".join(out)[-40:]
            if re.search(r"sp_executesql\s*N?$", prefix, re.I):
                dynamic.append("".join(buf))
            out.append("''")
            i = j + 1
        else:
            out.append(sql[i])
            i += 1
    return "".join(out), dynamic


def violations(code):
    found = []
    for word in re.findall(r"[A-Za-z_][A-Za-z_0-9]*", code):
        if word.upper() in FORBIDDEN:
            found.append(word.upper())
    for m in re.finditer(r"\bEXEC(UTE)?\b\s*([\w.\[\]]+)", code, re.I):
        if m.group(2).lower().replace("[", "").replace("]", "") != "sys.sp_executesql":
            found.append("EXEC " + m.group(2))
    for m in re.finditer(r"\bSET\b", code, re.I):
        if not ALLOWED_SET.match(code, m.start()):
            found.append("SET " + code[m.end():m.end() + 30].split("\n")[0].strip())
    if re.search(r"#\w", code):
        found.append("temp table (#)")
    if re.search(r"DECLARE\s+@\w+\s+TABLE", code, re.I):
        found.append("table variable")
    return found


def check(path):
    code, dynamic = strip(open(path, encoding="utf-8").read())
    found = violations(code)
    for body in dynamic:
        inner, nested = strip(body)
        found += violations(inner) + [f"nested dynamic SQL ({len(nested)})" for _ in nested[:1]]
    return found


if __name__ == "__main__":
    bad = 0
    for p in sys.argv[1:]:
        v = check(p)
        print(f"{'FAIL' if v else 'ok  '} {p}" + (f": {sorted(set(v))}" if v else ""))
        bad += bool(v)
    sys.exit(1 if bad else 0)
