#!/usr/bin/env python3
"""Deterministically sanitize a captured SCVMM fixture for commit.

The captured fixture is the raw ``ConvertTo-Json`` a SCVMM request's PowerShell
emits against the live server (the ``$fogSections`` shape for the fabric, the
flat identity for the server probe, the ``$fogOut`` answer for the VM-level
requests). Committing that raw capture would put real lab identifiers in the
tree, so this rewrites every identifier to an RFC 2606 placeholder while
leaving the WIRE SHAPE untouched: the same fields, the same types, the same
array lengths, the same null-versus-empty-versus-populated distinctions, and
the same cross-references (a host's ``HostClusterId`` still equals its
cluster's ``Id``; an adapter's name still equals its machine's).

Two properties make this the anchor of the drift check:

* Determinism. The same capture always sanitizes to the same bytes, so a fresh
  re-record sanitizes to the committed file and a diff of zero means "the live
  wire shape has not moved."
* No lab knowledge. Identifiers are recognised by SHAPE (a GUID, a Windows
  path, a dotted name) and by FIELD ROLE, never by their lab values, so this
  file carries no domain, host, or cluster name and stays safe to commit.

The VM-level modes (the §11.4(b) fixtures) trim the wire answer to the shape
``handle_mock_response`` reads — the listing's ``vms`` rows, the NIC verbs'
``network_adapter`` row, the display summary's whole compound object — and run
two passes: the first primes the identifier cache (a path component is a
machine name walked elsewhere in the document), the second sanitizes.

Usage:
    sanitize.py fabric       < raw.json   > get_scvmm_fabric.json
    sanitize.py server       < raw.json   > get_scvmm_server_info.json
    sanitize.py vm_listing   < raw.json   > get_scvmm_vm.json
    sanitize.py vm_summary   < raw.json   > get_scvmm_vm_display_summary.json
    sanitize.py vm_nic       < raw.json   > add_scvmm_vm_network_adapter.json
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
# An IPv4 or IPv6 address (the adapter's address arrays).
IPV4_RE = re.compile(r'^\d{1,3}(?:\.\d{1,3}){3}$')
IPV6_RE = re.compile(r'^[0-9A-Fa-f:]+:[0-9A-Fa-f:]*$')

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
    'vm': 'vm', 'network_adapters': 'network-adapter',
    'hard_drives': 'hard-drive', 'dvd_drives': 'dvd-drive',
}

# Fields whose values are identifiers and get scrubbed (matched case-insensitively).
NAME_FIELDS = frozenset((
    'name', 'fqdn', 'computername', 'path', 'cluster_name', 'logicalnetworkname',
    'hostname', 'hostclustername', 'vmnetworkname', 'vmsubnetname',
    'logicalswitchname', 'portclassificationname'))
DESC_FIELDS = frozenset(('description',))
# The machine's own identity rides inside these paths' components too (the
# placement directory and the machine-named disk path), so their components
# resolve through the identifier cache as well.
PATH_FIELDS = frozenset(('location', 'path', 'hostcomputerpath'))


class Sanitizer:
    def __init__(self, paths=False):
        self._cache = {}    # original identifier -> placeholder (cross-ref safe)
        self._counters = {}  # role -> last index used
        self._paths = paths  # the VM-level modes placeholder path components

    def _index(self, role):
        self._counters[role] = self._counters.get(role, 0) + 1
        return self._counters[role]

    def _name(self, role, original):
        if original in self._cache:
            return self._cache[original]
        placeholder = '%s-%d' % (role, self._index(role))
        # A dotted original was a FQDN; keep it a FQDN under example.com. In
        # the VM modes only, the bare form (the part before the first dot —
        # the machine's directory name) also caches under the same index, so
        # a placement path carrying it resolves to the machine's placeholder
        # family. The derivation only fills gaps, and the VM modes stay the
        # only ones that run it: a fabric document walks a FQDN and the
        # machine's bare name as separate fields, and the (a) fixtures keep
        # them as separate placeholders — pre-caching there would move them.
        if '.' in original and not PATH_RE.match(original):
            if self._paths:
                bare = original.split('.', 1)[0]
                if bare not in self._cache:
                    self._cache[bare] = '%s-%d' % (role, self._counters[role])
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

    def _path(self, node):
        # Every component that is a known identifier (or a machine name's bare
        # form) becomes its placeholder; the mount root, the structural
        # directories, and the template-named disk file survive untouched.
        return '\\'.join(self._cache.get(part, part) for part in node.split('\\'))

    def _address(self, node, field):
        if field.endswith('ipv4addresses') and IPV4_RE.match(node):
            raw = uuid.uuid5(GUID_NAMESPACE, node).bytes[:4]
            return '192.0.2.%d' % (raw[-1] % 254 + 1)
        if field.endswith('ipv6addresses') and IPV6_RE.match(node) and ':' in node:
            raw = uuid.uuid5(GUID_NAMESPACE, node.lower()).bytes[:2]
            return '2001:db8::%d' % (int.from_bytes(raw, 'big') % 65536 + 1)
        return node

    def _value(self, node, section, key):
        if not isinstance(node, str):
            return node  # numbers, booleans, null, and nested structures pass through
        field = (key or '').lower()

        if GUID_RE.match(node):
            return str(uuid.uuid5(GUID_NAMESPACE, node.lower()))
        if MAC_RE.match(node) and (field.endswith(('start', 'end')) or field == 'macaddress'):
            return self._mac(node)
        if field in DESC_FIELDS:
            # Lab descriptions quote the cluster; generic ones are not consumed,
            # so every populated description collapses to a role generic and an
            # empty or null one stays exactly as the wire had it.
            return node if node.strip() == '' else '%s description' % ROLE.get(section, section)
        if self._paths and field in PATH_FIELDS and PATH_RE.match(node):
            return self._path(node)
        if field in NAME_FIELDS:
            if PATH_RE.match(node):
                return node  # a standard mount path, not an identifier
            if section == 'server':
                return 'scvmm.example.com'
            return self._name(ROLE.get(section, 'name'), node)
        return self._address(node, field)  # enums, platform ints, and the like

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


def _vm_modes(kind):
    """The §11.4(b) modes: (root section, trim). The trim takes the wire
    answer down to the shape handle_mock_response reads."""
    return {
        'vm_listing': ('vm', lambda data: data.get('vms', data)),
        'vm_nic': ('network_adapters', lambda data: data.get('network_adapter', data)),
        'vm_summary': (None, lambda data: data),
    }.get(kind)


def sanitize(data, kind):
    spec = _vm_modes(kind)
    if spec is not None:
        root, trim = spec
        # Two passes, two fresh sanitizers: pass one primes the identifier
        # cache (paths reference names walked elsewhere), pass two sanitizes.
        # Same wire order, same cache assignments — deterministic bytes.
        build = (lambda s: s.walk(trim(data), root, None) if root else s.walk(trim(data)))
        build(Sanitizer(paths=True))
        return build(Sanitizer(paths=True))
    sanitizer = Sanitizer()
    if kind == 'server':
        # The flat identity probe: {name, product_version, fqdn}.
        return {k: sanitizer._value(v, 'server', k) for k, v in data.items()}
    return sanitizer.walk(data)


def main(argv):
    modes = ('fabric', 'server', 'vm_listing', 'vm_summary', 'vm_nic')
    if len(argv) != 2 or argv[1] not in modes:
        sys.stderr.write('usage: sanitize.py {%s} < capture.json\n' % '|'.join(modes))
        return 2
    data = json.load(sys.stdin)
    kind = argv[1]
    sys.stdout.write(json.dumps(sanitize(data, kind), indent=2, ensure_ascii=False))
    sys.stdout.write('\n')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
