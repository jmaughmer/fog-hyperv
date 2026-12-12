#!/usr/bin/env python3
"""Deterministically sanitize a captured SCVMM fixture for commit.

The captured fixture is the raw ``ConvertTo-Json`` a SCVMM request's PowerShell
emits against the live server (the ``$fogSections`` shape for the fabric, the
flat identity for the server probe). Committing that raw capture would put real
lab identifiers in the tree, so this rewrites every identifier to an RFC 2606
placeholder while leaving the WIRE SHAPE untouched: the same fields, the same
types, the same array lengths, the same null-versus-empty-versus-populated
distinctions, and the same cross-references (a host's ``HostClusterId`` still
equals its cluster's ``Id``).

Two properties make this the anchor of the drift check:

* Determinism. The same capture always sanitizes to the same bytes, so a fresh
  re-record sanitizes to the committed file and a diff of zero means "the live
  wire shape has not moved."
* No lab knowledge. Identifiers are recognised by SHAPE (a GUID, a Windows
  path, a dotted name) and by FIELD ROLE, never by their lab values, so this
  file carries no domain, host, or cluster name and stays safe to commit. (b)
  reuses it verbatim: a VM-level capture sanitizes through the same rules.

Usage:
    sanitize.py fabric   < raw.json   > get_scvmm_fabric.json
    sanitize.py server   < raw.json   > get_scvmm_server_info.json
"""

import json
import re
import sys
import uuid

# A fixed, synthetic namespace for the deterministic GUID placeholders. Any
# constant works; it only has to be stable so one real GUID always maps to the
# same placeholder and two distinct GUIDs to distinct ones.
GUID_NAMESPACE = uuid.UUID('aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee')

GUID_RE = re.compile(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$')
# A Windows drive path (C:\...) or a UNC path (\\server\...). These are the
# standard cluster-storage mount paths, not lab identifiers, so they survive.
PATH_RE = re.compile(r'^(?:[A-Za-z]:[\\/]|\\\\)')
# A MAC address, colon- or dash-separated.
MAC_RE = re.compile(r'^(?:[0-9A-Fa-f]{2}[:\-]){5}[0-9A-Fa-f]{2}$')

# The singular role prefix each section's names take in the placeholder.
ROLE = {
    'server': 'scvmm', 'clusters': 'cluster', 'hosts': 'node',
    'host_groups': 'host-group', 'clouds': 'cloud',
    'storage_classifications': 'storage-classification', 'csvs': 'csv',
    'vm_networks': 'vm-network', 'vm_subnets': 'subnet',
    'logical_switches': 'logical-switch',
    'port_classifications': 'port-classification',
    'mac_pools': 'mac-pool', 'ip_pools': 'ip-pool',
    'vm_templates': 'template', 'hardware_profiles': 'hardware-profile',
}

# Fields whose values are identifiers and get scrubbed (matched case-insensitively).
NAME_FIELDS = frozenset((
    'name', 'fqdn', 'computername', 'path', 'cluster_name', 'logicalnetworkname'))
DESC_FIELDS = frozenset(('description',))


class Sanitizer:
    def __init__(self):
        self._cache = {}    # original identifier -> placeholder (cross-ref safe)
        self._counters = {}  # role -> last index used

    def _index(self, role):
        self._counters[role] = self._counters.get(role, 0) + 1
        return self._counters[role]

    def _name(self, role, original):
        if original in self._cache:
            return self._cache[original]
        placeholder = '%s-%d' % (role, self._index(role))
        # A dotted original was a FQDN; keep it a FQDN under example.com.
        if '.' in original and not PATH_RE.match(original):
            placeholder += '.example.com'
        self._cache[original] = placeholder
        return placeholder

    def _mac(self, original):
        if original in self._cache:
            return self._cache[original]
        raw = uuid.uuid5(GUID_NAMESPACE, original.lower()).bytes[:6]
        placeholder = ':'.join('%02X' % byte for byte in raw)
        self._cache[original] = placeholder
        return placeholder

    def _value(self, node, section, key):
        if not isinstance(node, str):
            return node  # numbers, booleans, null, and nested structures pass through
        field = (key or '').lower()

        if GUID_RE.match(node):
            return str(uuid.uuid5(GUID_NAMESPACE, node.lower()))
        if MAC_RE.match(node) and field.endswith(('start', 'end')):
            return self._mac(node)
        if field in DESC_FIELDS:
            # Lab descriptions quote the cluster; generic ones are not consumed,
            # so every populated description collapses to a role generic and an
            # empty or null one stays exactly as the wire had it.
            return node if node.strip() == '' else '%s description' % ROLE.get(section, section)
        if field in NAME_FIELDS:
            if PATH_RE.match(node):
                return node  # a standard mount path, not an identifier
            if section == 'server':
                return 'scvmm.example.com'
            return self._name(ROLE.get(section, 'name'), node)
        return node  # enums, platform ints, OS metadata flags, and the like

    def walk(self, node, section=None, key=None):
        if isinstance(node, dict):
            # A top-level key that names a section becomes the child's section
            # context; any other key (a field, a nested object) inherits it.
            return {k: self.walk(v, k if _is_section(k) else section, k)
                    for k, v in node.items()}
        if isinstance(node, list):
            return [self.walk(v, section, key) for v in node]
        return self._value(node, section, key)


def _is_section(key):
    return key in ROLE


def sanitize(data, kind):
    sanitizer = Sanitizer()
    if kind == 'server':
        # The flat identity probe: {name, product_version, fqdn}.
        return {k: sanitizer._value(v, 'server', k) for k, v in data.items()}
    return sanitizer.walk(data)


def main(argv):
    if len(argv) != 2 or argv[1] not in ('fabric', 'server'):
        sys.stderr.write('usage: sanitize.py {fabric|server} < capture.json\n')
        return 2
    data = json.load(sys.stdin)
    kind = 'server' if argv[1] == 'server' else 'fabric'
    sys.stdout.write(json.dumps(sanitize(data, kind), indent=2, ensure_ascii=False))
    sys.stdout.write('\n')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
