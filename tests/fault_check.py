"""Plant small faults in the guard, one at a time, and list the faults that no case finds.

A rule without a case can break without a sign. Run this after a change to the guard or its cases:

    python3 tests/fault_check.py             all faults, about 40 seconds
    python3 tests/fault_check.py check_rm    only the faults inside functions whose name holds this text

Faults: a condition turned around, one side of an "and" or "or" removed, one entry of a list removed,
one alternative of a pattern removed. Exit 0 always: some faults change nothing that a case can see.
"""

import ast
import copy
import functools
import os
import signal
import sys
import tempfile
import types
from concurrent.futures import ProcessPoolExecutor

HERE = os.path.dirname(os.path.abspath(__file__))
HOOKS = os.path.join(HERE, "../claude/hooks")
FILES = ("guard.py", "shell_parse.py")


def pattern_faults(text):
    """The pattern with one alternative removed. Splits only at the outer level of a group."""
    if "|" not in text:
        return
    for i, c in enumerate(text):
        if c != "|" or text[i - 1] == "\\":
            continue
        end, depth = i + 1, 0
        while end < len(text) and not (depth == 0 and text[end] in "|)"):
            depth += {"(": 1, ")": -1}.get(text[end], 0) if text[end - 1] != "\\" else 0
            end += 1
        yield text[:i] + text[end:], text[i:end]


def faults(tree):
    """Yield (line, what, function). The function returns the source text with that one fault."""
    nodes = list(ast.walk(tree))
    for n, node in enumerate(nodes):

        def changed(edit, n=n):
            def source():
                new = copy.deepcopy(tree)
                edit(list(ast.walk(new))[n])
                return ast.unparse(ast.fix_missing_locations(new))

            return source

        if isinstance(node, (ast.If, ast.While, ast.IfExp)) and not isinstance(node.test, ast.Constant):
            yield (
                node.lineno,
                "condition turned around",
                changed(lambda x: setattr(x, "test", ast.UnaryOp(ast.Not(), x.test))),
            )
        elif isinstance(node, ast.BoolOp):
            for i in range(len(node.values)):
                what = "removed: " + ast.unparse(node.values[i])
                yield node.values[i].lineno, what, changed(lambda x, i=i: x.values.pop(i))
        elif isinstance(node, (ast.Set, ast.List, ast.Tuple)) and len(node.elts) > 2:
            for i, item in enumerate(node.elts):
                if isinstance(item, ast.Constant):
                    yield item.lineno, f"removed: {item.value!r}", changed(lambda x, i=i: x.elts.pop(i))
        elif isinstance(node, ast.Constant) and isinstance(node.value, str) and "\n" not in node.value:
            for new, gone in pattern_faults(node.value):
                yield node.lineno, f"pattern without {gone!r}", changed(lambda x, new=new: setattr(x, "value", new))


@functools.cache
def faults_of(name):
    with open(os.path.join(HOOKS, name)) as f:
        return list(faults(ast.parse(f.read())))


def survives(job):
    """True when all cases still pass with the fault. Runs in its own process."""
    name, _, _, number = job
    source = faults_of(name)[number][2]() if number is not None else None
    signal.alarm(3)  # a fault can make a loop endless
    try:
        modules = {}
        for f in ("shell_parse.py", "guard.py"):
            with open(os.path.join(HOOKS, f)) as src:
                text = source if source and f == name else src.read()
            modules[f] = types.ModuleType(f[:-3])
            modules[f].__file__ = os.path.join(HOOKS, f)
            sys.modules[f[:-3]] = modules[f]
            exec(compile(text, f, "exec"), modules[f].__dict__)  # noqa: S102 - our own source with one planted fault
        import guard_cases

        guard_cases.guard = modules["guard.py"]
        root = os.path.join(os.environ["GUARD_WORLDS"], str(os.getpid()))  # one for each process: no case changes it
        places = guard_cases.places_of(root) if os.path.isdir(root) else guard_cases.build_world(root)
        return next(guard_cases.failures(places), None) is None
    except BaseException:  # noqa: BLE001 - any crash counts as found, also sys.exit
        return False
    finally:
        signal.alarm(0)


def stop(*_):
    raise TimeoutError


def arm():
    """Set the time limit handler. The workers need it too, and Python 3.9 cannot send signal.signal to one."""
    signal.signal(signal.SIGALRM, stop)


def main():
    only, jobs = sys.argv[1] if len(sys.argv) > 1 else "", []
    for name in FILES:
        with open(os.path.join(HOOKS, name)) as f:
            tree = ast.parse(f.read())
        spans = [(n.lineno, n.end_lineno, n.name) for n in ast.walk(tree) if isinstance(n, ast.FunctionDef)]
        for number, (line, what, _) in enumerate(faults_of(name)):
            place = next((fn for a, b, fn in reversed(spans) if a <= line <= b), "top level")
            if only in place and place not in ("main", "log"):  # tests/test-bash-guard.sh covers these two
                jobs.append((name, f"{line} {place}", what, number))
    arm()
    if not survives((FILES[0], "", "", None)):  # then each fault would count as found
        sys.exit("a case fails or is too slow without a fault. Check it first: python3 tests/guard_cases.py")
    workers = max(1, (os.cpu_count() or 2) - 2)
    with ProcessPoolExecutor(workers, initializer=arm) as pool:
        missed = [j for j, alive in zip(jobs, pool.map(survives, jobs, chunksize=8)) if alive]
    for name, place, what, _ in missed:
        print(f"  no case finds  {name}:{place}: {what}")
    print(f"faults planted: {len(jobs)}, found: {len(jobs) - len(missed)}, not found: {len(missed)}")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as worlds:
        os.environ["GUARD_WORLDS"] = os.path.realpath(worlds)
        main()
