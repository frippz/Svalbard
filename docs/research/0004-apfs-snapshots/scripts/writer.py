#!/usr/bin/env python3
"""Keeps writing to a SQLite database in WAL mode and to a pair of files.

Usage: writer.py DIRECTORY, until it is killed. Invariants a consistent copy
keeps:
- every transaction moves an amount between two accounts and logs it, so the
  balances always sum to 0 and the ledger has one row per transaction;
- pair/first is always written before pair/second, so first >= second.
`committed` in the directory's parent holds the last committed transaction,
the least that a copy started afterwards must contain.
"""
import os
import random
import sqlite3
import sys

root = sys.argv[1]
os.makedirs(f"{root}/pair", exist_ok=True)
db = sqlite3.connect(f"{root}/app.db", isolation_level=None)
db.execute("pragma journal_mode=wal")
db.execute("pragma wal_autocheckpoint=200")
db.execute("create table if not exists account(id integer primary key, balance int, pad blob)")
db.execute("create table if not exists ledger(id integer primary key, amount int)")
if not db.execute("select count(*) from account").fetchone()[0]:
    db.execute("begin")
    db.executemany("insert into account values(?,0,?)",
                   ((i, random.randbytes(3000)) for i in range(20000)))
    db.execute("commit")
step = db.execute("select count(*) from ledger").fetchone()[0]


def replace(path, text):
    with open(f"{path}.new", "w") as f:
        f.write(text)
    os.rename(f"{path}.new", path)


while True:
    step += 1
    a, b = random.sample(range(20000), 2)
    db.execute("begin immediate")
    db.execute("update account set balance=balance+1, pad=randomblob(3000) where id=?", (a,))
    db.execute("update account set balance=balance-1, pad=randomblob(3000) where id=?", (b,))
    db.execute("insert into ledger values(?,1)", (step,))
    db.execute("commit")
    replace(f"{root}/pair/first", str(step))
    replace(f"{root}/pair/second", str(step))
    replace(f"{os.path.dirname(root)}/committed", str(step))
