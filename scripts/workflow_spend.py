"""Local GitHub workflow budget reservations in integer microdollars."""
import json
import os
import sqlite3
import subprocess
import sys
import time
from contextlib import closing
from decimal import Decimal, ROUND_CEILING
from pathlib import Path


def micros(value):
    amount = Decimal(str(value))
    if not amount.is_finite() or not 0 <= amount <= 1000000000:
        raise ValueError("invalid USD amount")
    return int((amount * 1000000).to_integral_value(rounding=ROUND_CEILING))


def dollars(value):
    return format(Decimal(value) / 1000000, "f")


def totals(db, scope, key, day):
    where, args = {
        "workflow": ("issue=?", (key,)),
        "project": ("project=? AND day=?", (key, day)),
        "global": ("day=?", (day,)),
    }[scope]
    return db.execute("""SELECT coalesce(sum(cost),0),
        coalesce(sum(CASE WHEN cost IS NULL THEN maximum END),0)
        FROM calls WHERE """ + where, args).fetchone()


def reserve(path, limits, issue, project, stage, amount, clock=time.time):
    maximum = micros(amount)
    if not maximum:
        raise ValueError("missing call limit")
    with closing(sqlite3.connect(path, timeout=10)) as db, db:
        db.execute("BEGIN IMMEDIATE")
        db.execute("""CREATE TABLE IF NOT EXISTS calls(
            id INTEGER PRIMARY KEY, issue TEXT, project TEXT, day INTEGER,
            stage TEXT, maximum INTEGER NOT NULL, cost INTEGER)""")
        day = int(clock()) // 86400
        issue = issue.lower()
        for scope, key in (("workflow", issue), ("project", project), ("global", "*")):
            if scope in limits:
                used = sum(totals(db, scope, key, day))
                if used + maximum > micros(limits[scope]):
                    return None
        return db.execute("INSERT INTO calls(issue,project,day,stage,maximum) VALUES(?,?,?,?,?)",
                          (issue, project, day, stage, maximum)).lastrowid


def settle(path, token, cost):
    with closing(sqlite3.connect(path)) as db, db:
        db.execute("UPDATE calls SET cost=? WHERE id=? AND cost IS NULL", (micros(cost), token))


def status(path, limits, now):
    if not path.exists():
        return []
    lines = []
    with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
        db.execute("BEGIN")
        keys = [("global", "*")]
        keys.extend(("project", p) for p, in db.execute("SELECT DISTINCT project FROM calls ORDER BY project"))
        keys.extend(("workflow", w) for w, in db.execute("SELECT DISTINCT issue FROM calls ORDER BY issue"))
        for scope, key in keys:
            spent, unknown = totals(db, scope, key, now // 86400)
            left = "unlimited"
            if scope in limits:
                left = dollars(max(0, micros(limits[scope]) - spent - unknown))
            lines.append(f"{scope} {key} spent={dollars(spent)} unknown={dollars(unknown)} remaining={left}")
    return lines


def run(path, limits, issue, project, stage, binary, *args):
    token = reserve(path, limits, issue, project, stage, args[args.index("--max-budget-usd")+1])
    if token is None:
        sys.exit("Workflow model budget exhausted")
    stream = "--output-format" in args
    options = [] if stream else ["--output-format", "json"]
    with subprocess.Popen([binary, *options, *args], stdout=subprocess.PIPE) as proc:
        last = b""
        for line in proc.stdout:
            sys.stdout.buffer.write(line)
            if line.strip():
                last = line
    if proc.returncode >= 0:
        try:
            result = json.loads(last, parse_float=Decimal)
            if isinstance(result, dict) and result.get("type") == "result":
                cost = result.get("total_cost_usd")
                if type(cost) in (Decimal, int):
                    settle(path, token, cost)
        except (ValueError, ArithmeticError):
            pass
    return proc.returncode


if __name__ == "__main__":
    path = Path(sys.argv[1]) / "spend.db"
    limits = json.loads(os.environ["EA_WORKFLOW_BUDGET"])
    if not isinstance(limits, dict) or set(limits) - {"workflow", "global", "project"}:
        sys.exit("Invalid workflow limits")
    if sys.argv[2] == "status":
        for line in status(path, limits, int(sys.argv[3])):
            print(line)
    else:
        sys.exit(run(path, limits, *sys.argv[2:]))
