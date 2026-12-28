"""On a failed test, show each running machine's units and processes.

A boot that hangs on one unit otherwise reports only a timeout.
"""

import datetime as dt

COMMAND = "initctl list 2>&1 || true; echo; ps -eo pid,ppid,stat,args 2>&1 || true"


def dump_units(machines) -> None:
    for machine in machines:
        if not machine.is_up():
            continue
        try:
            _, out = machine.execute(
                COMMAND, check_return=False, timeout=dt.timedelta(seconds=30)
            )
        except BaseException as e:
            out = f"could not ask: {e}"
        machine.log("units and processes at failure:\n" + out)
