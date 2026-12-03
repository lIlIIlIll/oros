#!/usr/bin/env python3
"""Offline controls for a real normalized scope-drain log."""
import ast
from pathlib import Path
import re
import sys

script, raw = map(Path, sys.argv[1:])
blocks = re.findall(r'^python\n(.*?)^end$', script.read_text(), re.M | re.S)
functions = [node for block in blocks for node in ast.parse(block).body
             if isinstance(node, ast.FunctionDef) and node.name == 'drain_order_ok']
assert len(functions) == 1
namespace = {}
exec(compile(ast.Module(body=functions, type_ignores=[]), str(script), 'exec'), namespace)
ok = namespace['drain_order_ok']
events = re.findall(r'^\[scope-drain\] (.+)$', raw.read_text(), re.M)


def move_earlier(event, before):
    copy = [e for e in events if e != event]
    copy.insert(copy.index(before), event)
    return copy


cases = [('recorded-positive', events, True),
         ('callback-pending-cannot-substitute-physical-drain', [e for e in events if e != 'drain-parked'], False),
         ('retire-before-physical-park', move_earlier('retire-enter', 'drain-parked'), False),
         ('wake-before-real-decrement', move_earlier('drain-runnable', 'remaining-zero'), False),
         ('join-before-child-drain-return', move_earlier('inner-joined', 'drain-return'), False),
         ('duplicate-drain-node', events[:3] + ['drain-queue-enrolled'] + events[3:], False)]
for label, trace, expected in cases:
    result = ok(trace)
    print(f'{label}: {"accepted" if result else "rejected"}')
    assert result == expected, label
