#!/usr/bin/env python3
"""A write never makes a damaged SQLite file worse (R2.3, DE-60).

Seventy-two damaged files are made from one SQLite database (the corpus of
the deep audit, AUDIT-16): a bad header, page count, freelist, overflow
chain, cell, record, interior page, index or schema. Each is read and then
written by the facade in a child process (CPython's sqlite3 on
sqlite3_miraidb), and SQLite's integrity_check judges the file before and
after the write. The rules: the facade neither crashes nor hangs; the
workload SQLite refuses on a copy, the facade refuses too; damage is not reported as a
constraint; and the check after the write is no worse than before it: a
file that was whole stays whole, a damaged one stays readable to SQLite.

    python scripts/sqlite_corrupt_corpus.py [path/to/sqlite3_miraidb.dll] [case ...]
"""

from __future__ import annotations

import json
import os
import shutil
import sqlite3
import struct
import subprocess
import sys
import tempfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
from python_sqlite3 import stage  # noqa: E402

CHILD = r"""
import json, sqlite3, sys, time
path = sys.argv[1]
out = {}
t0 = time.time()
try:
    c = sqlite3.connect(path, isolation_level=None, timeout=2)
    out["version"] = sqlite3.sqlite_version
    names = [r[0] for r in c.execute("select name from sqlite_master where type='table'")]
    for n in names:
        c.execute(f'select * from "{n}"').fetchall()
    c.execute("begin")
    c.execute("insert into t(a,b) values('zz-new', randomblob(3000))")
    c.execute("insert into t(a,b) values('zz-new2', 'x')")
    c.execute("delete from t where id % 5 = 0")
    c.execute("update t set a = a || '-u' where id % 3 = 0")
    c.execute("commit")
    c.close()
    out["ok"] = True
except Exception as e:
    out["err"] = type(e).__name__ + ": " + str(e)[:160]
out["secs"] = round(time.time() - t0, 2)
print(json.dumps(out))
"""

PS = 1024

# The cases the facade still gets wrong, by the rule they break (DE-60). The
# gate is a ratchet: one of these that passes fails the gate until it is
# taken off the list, and any other case that breaks a rule fails it.
KNOWN = {
    # The free list is used without checking it (SQF-8): SQLite finds it
    # damaged when the commit needs a page.
    "freelist_count_huge": "lax",
    "freelist_leaf_is_index_root": "lax",
    "freelist_leaf_is_live_root": "lax",
    "freelist_leaf_is_page1": "lax",
    "freelist_trunk_cycle": "lax",
    "freelist_trunk_page1": "lax",
    "freelist_trunk_past_end": "lax",
    # A header page count past the file, which SQLite trusts and refuses.
    "hdr_pagecount_gt_file": "lax",
    "hdr_pagecount_huge": "lax",
    # A page of the wrong type, a right child of 0 (SQF-9).
    "index_leaf_as_table_leaf": "lax",
    "interior_right_zero": "lax",
    # Versions and schema format past what SQLite reads (SQF-10).
    "format_version_3": "lax",
    "schema_format_9": "lax",
    # Schemas SQLite refuses as malformed (SQF-10).
    "schema_dup_table_name": "lax",
    "schema_sql_garbage": "lax",
    "schema_trigger_bad": "lax",
    "schema_type_null": "lax",
    "schema_unknown_type_row": "lax",
    "schema_view_bad": "lax",
    # Damage reported as a constraint (SQF-11).
    "duplicate_rowid": "constraint",
    "interior_child_other_table": "constraint",
}


def generate(C: str) -> dict[str, str]:
    """The corpus, as the audit's gen.py makes it."""
    BASE = os.path.join(C, "base.sqlite")
    def make_base(BASE):
        if os.path.exists(BASE): os.remove(BASE)
        c = sqlite3.connect(BASE)
        c.execute('pragma page_size=1024'); c.execute('pragma journal_mode=delete')
        c.execute('create table t(id integer primary key, a text, b blob)')
        c.execute('create index ta on t(a)')
        c.execute('create table u(x, y)')
        for i in range(1, 401):
            c.execute('insert into t values(?,?,?)', (i, f'row{i:04d}', b'\x01' * (2500 if i % 50 == 0 else 20)))
        for i in range(50): c.execute('insert into u values(?,?)', (i, 'v' * 10))
        c.commit()
        c.execute('delete from t where id between 100 and 160'); c.commit()
        c.close()

    def pages(path):
        c = sqlite3.connect(path)
        r = dict((n, rp) for n, rp in c.execute('select name, rootpage from sqlite_master'))
        c.close(); return r

    def rd(p): return bytearray(open(p, 'rb').read())
    def wr(name, data):
        path = os.path.join(C, name + '.sqlite'); open(path, 'wb').write(bytes(data)); return path

    def pg(data, n): return (n - 1) * PS
    def hdr(data, n): return pg(data, n) + (100 if n == 1 else 0)
    def be16(d, a): return struct.unpack('>H', d[a:a+2])[0]
    def be32(d, a): return struct.unpack('>I', d[a:a+4])[0]
    def put16(d, a, v): d[a:a+2] = struct.pack('>H', v)
    def put32(d, a, v): d[a:a+4] = struct.pack('>I', v)

    def first_leaf(d, root):
        n = root
        while d[hdr(d, n)] in (5, 2):
            h = hdr(d, n); ptr = be16(d, h + 12); n = be32(d, pg(d, n) + ptr)
        return n

    def find_overflow_cell(d, root):
        # walk table leaves; find cell with overflow (payload > max local)
        stack = [root]
        while stack:
            n = stack.pop(); h = hdr(d, n); t = d[h]; cnt = be16(d, h + 3)
            if t == 5:
                for i in range(cnt):
                    ptr = be16(d, h + 12 + 2*i); stack.append(be32(d, pg(d, n) + ptr))
                stack.append(be32(d, h + 8)); continue
            for i in range(cnt):
                ptr = be16(d, h + 8 + 2*i); a = pg(d, n) + ptr
                # varint payload len
                v = 0; k = 0
                while True:
                    b = d[a + k]; v = (v << 7) | (b & 0x7f); k += 1
                    if b < 0x80: break
                if v > PS - 35:
                    # skip rowid varint
                    j = a + k
                    while d[j] >= 0x80: j += 1
                    j += 1
                    U = PS; mn = ((U-12)*32//255)-23; local = mn + (v-mn) % (U-4)
                    if local > U - 35: local = mn
                    return n, i, j + local  # offset of overflow pointer
        return None

    make_base(BASE)
    R = pages(BASE)
    base = rd(BASE)
    npages = len(base) // PS
    cases = {}
    def case(name, d): cases[name] = wr(name, d)

    d = rd(BASE); put16(d, 16, 0); case('pagesize_0', d)
    d = rd(BASE); put16(d, 16, 1000); case('pagesize_1000', d)
    d = rd(BASE); put16(d, 16, 1); case('pagesize_65536_on_1k', d)
    d = rd(BASE); put16(d, 16, 256); case('pagesize_256', d)
    d = rd(BASE); d[20] = 255; case('reserved_255', d)
    d = rd(BASE); put32(d, 28, 0); case('hdr_pagecount_0', d)
    d = rd(BASE); put32(d, 28, 0xFFFFFFFF); case('hdr_pagecount_huge', d)
    d = rd(BASE); put32(d, 28, npages * 4); put32(d, 92, be32(d, 24)); case('hdr_pagecount_gt_file', d)
    d = rd(BASE); put32(d, 28, npages - 10); put32(d, 92, be32(d, 24) + 1); case('hdr_pagecount_stale_small', d)
    d = rd(BASE); put32(d, 56, 2); case('encoding_utf16', d)
    d = rd(BASE); put32(d, 56, 77); case('encoding_77', d)
    d = rd(BASE); d[18] = 3; d[19] = 3; case('format_version_3', d)
    d = rd(BASE); d = d[:len(d)//2 + 300]; case('truncated_mid_page', d)
    d = rd(BASE); d = d[:100]; case('only_header', d)
    d = rd(BASE); put32(d, 44, 9); case('schema_format_9', d)
    # freelist
    fl = be32(base, 32); nfree = be32(base, 36)
    print('freelist trunk', fl, 'free', nfree, 'pages', npages, 'roots', R)
    if fl:
        d = rd(BASE); put32(d, pg(d, fl) + 8, 1); case('freelist_leaf_is_page1', d)
        d = rd(BASE); put32(d, pg(d, fl) + 8, R['t']); case('freelist_leaf_is_live_root', d)
        d = rd(BASE); put32(d, pg(d, fl) + 4, 0); put32(d, pg(d, fl), fl); put32(d, 36, 1000); case('freelist_trunk_cycle', d)
        d = rd(BASE); put32(d, pg(d, fl) + 4, 0xFFFFFFFF); case('freelist_count_huge', d)
        d = rd(BASE); put32(d, 32, 1); case('freelist_trunk_page1', d)
        d = rd(BASE); put32(d, 32, npages + 50); case('freelist_trunk_past_end', d)
        leaf1 = be32(base, pg(base, fl) + 8)
        d = rd(BASE); put32(d, pg(d, fl) + 8, R['ta']); case('freelist_leaf_is_index_root', d)
    # overflow chain
    oc = find_overflow_cell(base, R['t'])
    print('overflow cell', oc)
    if oc:
        n, i, at = oc; ov = be32(base, pg(base, n) + at - pg(base, n)) if False else be32(base, at)
        d = rd(BASE); put32(d, pg(d, ov), ov); case('overflow_cycle_self', d)
        d = rd(BASE); put32(d, at, npages + 100); case('overflow_ptr_past_end', d)
        d = rd(BASE); put32(d, at, 1); case('overflow_ptr_page1', d)
        d = rd(BASE); put32(d, at, 0); case('overflow_ptr_zero', d)
    # leaf corruptions on t's first leaf
    L = first_leaf(base, R['t']); h = hdr(base, L)
    d = rd(BASE); put16(d, h + 8, 0xFFFF); case('cellptr_out_of_range', d)
    d = rd(BASE); put16(d, h + 8, PS - 1); case('cellptr_last_byte', d)
    d = rd(BASE); put16(d, h + 3, 0xFFFF); case('cellcount_huge', d)
    d = rd(BASE); d[h] = 0; case('page_type_0', d)
    d = rd(BASE); d[h] = 10; case('table_leaf_as_index_leaf', d)
    ptr = be16(base, h + 8); a = pg(base, L) + ptr
    d = rd(BASE); d[a:a+9] = b'\xff' * 9; case('varint_payload_overflow', d)
    d = rd(BASE); d[a] = 0x7f; case('payload_len_lie_127', d)
    d = rd(BASE); d[a:a+3] = bytes([0x81, 0x80, 0x00]); case('payload_len_lie_16k', d)
    # record header corruption: first byte after rowid varint is header len
    j = a + 1
    while base[j] >= 0x80: j += 1
    j += 1
    d = rd(BASE); d[j] = 0x7f; case('record_header_len_lie', d)
    d = rd(BASE); d[j + 2] = 10; case('record_serial_10', d)
    d = rd(BASE); d[j + 2] = 0x7f; case('record_text_len_lie', d)
    d = rd(BASE); d[j + 1:j + 2] = b'\x80'; case('record_serial_varint_cont', d)
    # duplicate rowid: set rowid of cell 1 equal to cell 0
    d = rd(BASE); p2 = pg(d, L) + be16(d, h + 10); d[p2 + 1] = d[a + 1]; case('duplicate_rowid', d)
    # interior loops
    rt = R['t']; hr = hdr(base, rt)
    if base[hr] == 5:
        d = rd(BASE); put32(d, hr + 8, rt); case('interior_right_self', d)
        d = rd(BASE); put32(d, hr + 8, 0); case('interior_right_zero', d)
        c0 = pg(base, rt) + be16(base, hr + 12)
        d = rd(BASE); put32(d, c0, rt); case('interior_child_self', d)
        d = rd(BASE); put32(d, c0, be32(base, hr + 8)); case('interior_child_dup_right', d)
        d = rd(BASE); put32(d, c0, R['u']); case('interior_child_other_table', d)
        d = rd(BASE); put32(d, c0, npages + 999); case('interior_child_past_end', d)
    # index corruption
    ri = R['ta']; IL = first_leaf(base, ri); hi = hdr(base, IL)
    d = rd(BASE)
    ci = pg(d, IL) + be16(d, hi + 8)
    # index cell: payload len, header len, serial a, serial rowid ... rowid at end of payload; set rowid byte to large
    plen = d[ci]; end = ci + 1 + plen
    d[end - 1] = 0x7d; case('index_rowid_nowhere', d)
    d = rd(BASE); d[hi] = 13; case('index_leaf_as_table_leaf', d)
    # schema
    def schema_sql(old, new):
        d = rd(BASE); i = d.find(old.encode()); assert i > 0, old
        nb = new.encode(); assert len(nb) == len(old), (new, len(nb), len(old))
        d[i:i+len(nb)] = nb; return d
    case('schema_sql_garbage', schema_sql('CREATE TABLE u(x, y)', 'CREATE TABLE u(x,,y)'))
    case('schema_sql_unbalanced', schema_sql('CREATE TABLE u(x, y)', 'CREATE TABLE u(x, y('))
    case('schema_sql_trailing', schema_sql('CREATE TABLE u(x, y)', 'CREATE TABLE u(x)  y'))
    case('schema_sql_not_create', schema_sql('CREATE TABLE u(x, y)', 'SELECT 1 FROM u, xyz'))
    case('schema_index_bad', schema_sql('CREATE INDEX ta on t(a)', 'CREATE INDEX ta on t(q)'))
    case('schema_index_unparsable', schema_sql('CREATE INDEX ta on t(a)', 'CREATE INDEX ta on t(a '))
    case('schema_dup_table_name', schema_sql('CREATE TABLE u(x, y)', 'CREATE TABLE t(x, y)'))
    case('schema_index_on_missing_table', schema_sql('CREATE INDEX ta on t(a)', 'CREATE INDEX ta on q(a)'))
    # root page past end via sqlite_master record? root is int serial 1 byte; set via SQL writable_schema
    def ws(name, sql):
        p = os.path.join(C, name + '.sqlite'); shutil.copy(BASE, p)
        c = sqlite3.connect(p); c.execute('pragma writable_schema=1'); c.execute(sql); c.commit(); c.close()
        cases[name] = p
    ws('schema_root_past_end', "update sqlite_master set rootpage=60000 where name='u'")
    ws('schema_root_zero', "update sqlite_master set rootpage=0 where name='u'")
    ws('schema_root_shared', f"update sqlite_master set rootpage={R['t']} where name='u'")
    ws('schema_root_negative', "update sqlite_master set rootpage=-5 where name='u'")
    ws('schema_root_text', "update sqlite_master set rootpage='abc' where name='u'")
    ws('schema_index_root_is_table', f"update sqlite_master set rootpage={R['u']} where name='ta'")
    ws('schema_type_null', "update sqlite_master set type=NULL where name='u'")
    ws('schema_sql_blob', "update sqlite_master set sql=x'00ff' where name='u'")
    ws('schema_huge_sql', "update sqlite_master set sql='CREATE TABLE u(' || replace(hex(zeroblob(20000)),'00','x,') || 'y)' where name='u'")
    ws('schema_deep_parens', "update sqlite_master set sql='CREATE TABLE u(x CHECK(' || replace(hex(zeroblob(5000)),'00','((') || '1' || replace(hex(zeroblob(5000)),'00','))') || '))' where name='u'")
    ws('schema_view_bad', "insert into sqlite_master values('view','v','v',0,'CREATE VIEW v AS SELEC garbage')")
    ws('schema_trigger_bad', "insert into sqlite_master values('trigger','tr','t',0,'CREATE TRIGGER tr garbage')")
    ws('schema_without_rowid_noPK', "update sqlite_master set sql='CREATE TABLE u(x, y) WITHOUT ROWID' where name='u'")
    ws('schema_unknown_type_row', "insert into sqlite_master values('blah','b','b',3,'CREATE BLAH')")
    # invalid utf8 text in rows
    d = rd(BASE); i = d.find(b'row0005'); d[i:i+3] = b'\xff\xfe\xc0'; case('text_invalid_utf8', d)
    # deep interior chain: pages beyond depth 64 can't be made with real tree; make master root interior pointing to itself
    d = rd(BASE); d[100] = 5; put16(d, 103, 0); put32(d, 108, 1); case('master_interior_self', d)
    d = rd(BASE); d[100] = 0; case('master_page_type_0', d)
    return cases


def run_child(path: str, env: dict, cwd: str) -> dict:
    try:
        done = subprocess.run([sys.executable, "-c", CHILD, path], env=env, cwd=cwd,
                              capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return {"hang": True}
    lines = done.stdout.strip().splitlines()
    if done.returncode != 0 or not lines:
        return {"crash": done.returncode, "stderr": done.stderr.strip()[-160:]}
    return json.loads(lines[-1])


def check(path: str) -> tuple[int, str]:
    """SQLite's verdict: 0 whole, 1 damaged but readable, 2 unreadable."""
    cx = sqlite3.connect(path)
    try:
        rows = [r[0] for r in cx.execute("pragma integrity_check").fetchall()]
    except Exception as error:  # the verdict is the message
        return 2, "error: " + str(error)[:70]
    finally:
        cx.close()
    if rows == ["ok"]:
        return 0, "ok"
    return 1, f"damaged: {rows[0][:60]} (+{len(rows) - 1})"


def main() -> int:
    args = sys.argv[1:]
    facade = args.pop(0) if args and args[0].endswith((".dll", ".so", ".dylib")) else os.path.join("bin", "sqlite3_miraidb.dll")
    only = set(args)
    if not os.path.exists(facade):
        print(f"sqlite corrupt corpus: no facade at {facade}")
        return 1
    failures: list[str] = []
    worse = lax = known = 0
    with tempfile.TemporaryDirectory() as staged, tempfile.TemporaryDirectory() as work:
        stage(os.path.abspath(facade), staged)
        env = dict(os.environ)
        env["PYTHONPATH"] = staged + os.pathsep + env.get("PYTHONPATH", "")
        cases_dir = os.path.join(work, "cases")
        os.makedirs(cases_dir)
        cases = generate(cases_dir)
        run_dir = os.path.join(work, "run")
        os.makedirs(run_dir)
        for name, source in sorted(cases.items()):
            if only and name not in only:
                continue
            path = os.path.join(run_dir, name + ".sqlite")
            shutil.copy(source, path)
            reference = os.path.join(run_dir, name + ".reference.sqlite")
            shutil.copy(source, reference)
            before, said_before = check(path)
            result = run_child(path, env, staged)
            # The same workload on SQLite itself, on a copy: what it refuses,
            # the facade refuses too.
            sqlite_result = run_child(reference, dict(os.environ), work)
            after, said_after = check(path)
            rule, problem = "", ""
            if "crash" in result or "hang" in result:
                rule, problem = "crash", f"the facade {'hung' if 'hang' in result else 'crashed'}: {result}"
            elif after > before:
                worse += 1
                rule, problem = "worse", f"before the write {said_before}; after it {said_after}; the facade said {result.get('err', 'ok')}"
            elif "err" in sqlite_result and "err" not in result:
                lax += 1
                rule, problem = "lax", f"SQLite refuses the workload ({sqlite_result['err']}) and the facade wrote it; after it {said_after}"
            elif "err" in result and "constraint" in result["err"].lower():
                rule, problem = "constraint", f"the facade reported damage as a constraint: {result['err']}"
            if name in KNOWN:
                if rule == KNOWN[name]:
                    known += 1
                elif rule:
                    failures.append(f"{name}: known for {KNOWN[name]}, now {rule}: {problem}")
                else:
                    failures.append(f"{name}: passes now; take it off KNOWN")
            elif rule:
                failures.append(f"{name}: {problem}")
            if only:
                print(f"{name}: before {said_before}; after {said_after}; facade {result.get('err', 'ok')}; SQLite {sqlite_result.get('err', 'ok')}")
        count = len(cases) if not only else len(only)
    for line in failures:
        print(line)
    print(f"sqlite corrupt corpus: {count} damaged files, {worse} made worse by a write, {lax} written though SQLite refuses them, {known} of them known (DE-60), {len(failures)} problem(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
