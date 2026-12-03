#!/usr/bin/env python3
"""Recheck normalized copies of real GDB event logs, never the inferior."""
import ast
import collections
from pathlib import Path
import re
import sys


def predicate(script, name):
    # Load the exact same pure predicate as the online debugger, without gdb.
    chunks = re.findall(r'^python\n(.*?)^end$', script.read_text(), re.M | re.S)
    functions = [node for chunk in chunks for node in ast.parse(chunk).body
                 if isinstance(node, ast.FunctionDef) and node.name == name]
    assert len(functions) == 1, (script, name)
    namespace = {'collections': collections}
    exec(compile(ast.Module(body=functions, type_ignores=[]), str(script), 'exec'), namespace)
    return namespace[name]


def swap(events, one, two):
    copy = events.copy()
    first, second = copy.index(one), copy.index(two)
    copy[first], copy[second] = copy[second], copy[first]
    return copy


def check(label, actual, expected):
    print(f'{label}: {"accepted" if actual else "rejected"}')
    assert actual == expected, label


def i1_events(path):
    return [(stage, int(key), projection) for stage, key, projection in re.findall(
        r'^\[i1\] (entry|stored|normal-return) key=(\d+) projection=([a-z-]+)$', path.read_text(), re.M)]


scripts, logs = map(Path, sys.argv[1:])
i1_ok = predicate(scripts/'i1-identity.gdb', 'i1_events_ok')
p1 = i1_events(logs/'p1-authority.log')
expected = {(0, 'engine-ready'), (1, 'pre-async'), (2, 'pre-direct'), (3, 'submitted'),
            (4, 'close'), (4, 'abort'), (5, 'close'), (5, 'abort')}
check('i1 original', i1_ok(p1, expected), True)
duplicate_receiver = [(stage, key, 'close' if (key, projection) == (4, 'abort') else projection)
                      for stage, key, projection in p1]
check('i1 collapse terminal key=4 abort onto close', i1_ok(duplicate_receiver, expected), False)
check('i1 missing actual key=2 store', i1_ok([e for e in p1 if e != ('stored', 2, 'pre-direct')], expected), False)
check('i1 key=3 return preceding store', i1_ok(swap(p1, ('stored', 3, 'submitted'),
                                                  ('normal-return', 3, 'submitted')), expected), False)
m23 = i1_events(logs/'nm-m23-alloc-fail.log')
check('m23 original', i1_ok(m23, expected), True)
check('m23 wrong facade for native allocation key=2', i1_ok([
    (stage, key, 'pre-async' if key == 2 else projection) for stage, key, projection in m23], expected), False)
escaped = i1_events(logs/'escaped-invoke.log')
expected = {(1, 'escaped-submitted')}
check('m25 original', i1_ok(escaped, expected), True)
check('m25 duplicate key=1 actual store', i1_ok(escaped[:2] + escaped[1:], expected), False)
check('m25 unrelated key substituted', i1_ok([(stage, 2, projection) for stage, _, projection in escaped], expected), False)

m11_errors = predicate(scripts/'m11-monitor.gdb', 'm11_order_errors')
m11 = re.findall(r'^\[m11-monitor\] key=1 (.+)$', (logs/'m11-seal.log').read_text(), re.M)
check('m11 original', not m11_errors(m11), True)
check('m11 observer 4 registered before seal', not m11_errors(swap(m11, 'registered=4', 'seal')), False)
check('m11 observer 4 made runnable before authority', not m11_errors(swap(m11, 'ready=4', 'authority-returned')), False)
check('m11 duplicate runnable handoff', not m11_errors(m11 + ['ready=2']), False)
check('m11 missing observer 3 registration', not m11_errors([e for e in m11 if e != 'registered=3']), False)
