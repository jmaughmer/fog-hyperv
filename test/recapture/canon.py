#!/usr/bin/env python3
"""Canonicalize a sanitized SCVMM fixture for the drift check's diff.

The committed fixture keeps the live capture's field and array order, and the
drift check compares WIRE SHAPE — not enumeration order, and not the counters
that tick on every refresh. This rewrites both sides of a comparison into one
canonical form: object keys sorted, arrays sorted by their canonical
serialization, and the volatile counters blanked. A diff of zero then means the
shape has not moved, no matter the order or a changed free-space figure. (b)
reuses it verbatim for the VM-level fixtures.
"""

import json
import sys

# Counters that change on every refresh and carry no wire-shape meaning.
VOLATILE = frozenset(('free_space', 'AvailableAddresses'))


def canon(node, key=None):
    if key in VOLATILE:
        return 0
    if isinstance(node, dict):
        return {k: canon(v, k) for k, v in sorted(node.items())}
    if isinstance(node, list):
        items = [canon(v) for v in node]
        return sorted(items, key=lambda item: json.dumps(item, sort_keys=True))
    return node


def main():
    data = json.load(sys.stdin)
    sys.stdout.write(json.dumps(canon(data), indent=2, ensure_ascii=False))
    sys.stdout.write('\n')
    return 0


if __name__ == '__main__':
    sys.exit(main())
