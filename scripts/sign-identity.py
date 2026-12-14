#!/usr/bin/env python3
"""Print the SHA-1 of the Developer ID Application certificate to sign with.

codesign refuses a name that matches two certificates ("ambiguous"), so release signing
names the certificate by its SHA-1 fingerprint. With several matches the one that expires
latest wins. Prints nothing and exits 0 when the keychain has no such identity.

    python3 -I scripts/sign-identity.py
"""
from datetime import datetime
import re
import subprocess
import sys

TEAM_ID = '3524374A2S'

IDENTITY_LINE = re.compile(r'^\s*\d+\)\s+([0-9A-Fa-f]{40})\s+"(Developer ID Application: [^"]*)"')
PEM_BLOCK = re.compile(r'-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----', re.DOTALL)


def developer_id_identities(listing):
    """(sha1, name) for each of our team's Developer ID Application lines of `security find-identity`, in order."""
    found = []
    for line in listing.splitlines():
        match = IDENTITY_LINE.match(line)
        if match:
            if match.group(2).endswith(f'({TEAM_ID})'):
                found.append((match.group(1).upper(), match.group(2)))
    return found


def choose_identity(listing, expiries):
    """SHA-1 of the Developer ID identity that expires latest.

    expiries maps SHA-1 to a comparable expiry. Ranking needs an expiry for every candidate;
    if any is unreadable, the last listed match wins for the whole set and stderr says so.
    """
    found = developer_id_identities(listing)
    if not found:
        return None
    if len(found) == 1:
        return found[0][0]
    known = {sha1.upper(): expiry for sha1, expiry in expiries.items()}
    if all(sha1 in known for sha1, _ in found):
        return max((known[sha1], index, sha1) for index, (sha1, _) in enumerate(found))[2]
    chosen = found[-1][0]
    print(f'sign-identity: could not read certificate expiry; using the last listed identity {chosen}',
          file=sys.stderr)
    return chosen


def certificate_expiries(name):
    """Map SHA-1 to expiry for every keychain certificate named `name`; empty when unreadable."""
    try:
        dump = subprocess.run(['security', 'find-certificate', '-a', '-Z', '-p', '-c', name],
                              capture_output=True, text=True, timeout=30).stdout
    except (OSError, subprocess.SubprocessError):
        return {}
    expiries = {}
    sha1 = None
    for match in re.finditer(r'SHA-1 hash:\s*([0-9A-Fa-f]{40})|' + PEM_BLOCK.pattern, dump, re.DOTALL):
        if match.group(1):
            sha1 = match.group(1).upper()
            continue
        if sha1 is None:
            continue
        try:
            end = subprocess.run(['openssl', 'x509', '-noout', '-enddate'], input=match.group(0) + '\n',
                                 capture_output=True, text=True, timeout=30).stdout.strip()
            expiries[sha1] = datetime.strptime(' '.join(end.split('=', 1)[1].split()), '%b %d %H:%M:%S %Y %Z')
        except (OSError, subprocess.SubprocessError, IndexError, ValueError):
            pass
        sha1 = None
    return expiries


def default_identity():
    listing = subprocess.run(['security', 'find-identity', '-v', '-p', 'codesigning'],
                             capture_output=True, text=True).stdout
    found = developer_id_identities(listing)
    expiries = {}
    if len(found) > 1:
        for name in sorted({name for _, name in found}):
            expiries.update(certificate_expiries(name))
    return choose_identity(listing, expiries)


if __name__ == '__main__':
    print(default_identity() or '')
