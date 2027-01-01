#!/usr/bin/env python3
"""Check a Developer ID provisioning profile and write the app's entitlements with CloudKit added.

A Mac app signed with these restricted entitlements but no matching embedded profile is killed at
launch, so scripts/build-app.sh only signs with this output when it also embeds the profile.

Prints the SHA-1 of the Developer ID identity it checked, which is the one to sign with. Without
--identity (or with an empty one) that is the latest-expiring keychain identity the profile lists.

    python3 -I scripts/icloud-entitlements.py PROFILE BASE_ENTITLEMENTS OUTPUT
        [--environment Production|Development] [--identity NAME_OR_SHA1]
"""
import argparse
from datetime import datetime, timedelta, timezone
import hashlib
import importlib.util
from pathlib import Path
import plistlib
import subprocess
import sys
from xml.parsers.expat import ExpatError

TEAM_ID = '3524374A2S'
APP_ID = f'{TEAM_ID}.com.codeswhat.mouthtype'
CONTAINER = 'iCloud.com.codeswhat.mouthtype'
ENVIRONMENTS = ('Production', 'Development')
WARN_BEFORE_EXPIRY = timedelta(days=60)


class ProfileError(RuntimeError):
    """Why a profile or identity can't be used, as one line."""


def icloud_entitlements(environment='Production'):
    return {
        'com.apple.application-identifier': APP_ID,
        'com.apple.developer.team-identifier': TEAM_ID,
        'com.apple.developer.icloud-container-identifiers': [CONTAINER],
        'com.apple.developer.icloud-services': ['CloudKit'],
        'com.apple.developer.icloud-container-environment': environment,
    }


def decode_profile(path):
    """The property list inside the profile's CMS wrapper."""
    try:
        decoded = subprocess.run(['security', 'cms', '-D', '-i', str(path)],
                                 capture_output=True, check=True, timeout=30).stdout
        profile = plistlib.loads(decoded)
    except (OSError, subprocess.SubprocessError, ValueError, ExpatError):
        raise ProfileError(f'Cannot read the provisioning profile {path}')
    if not isinstance(profile, dict):
        raise ProfileError(f'Cannot read the provisioning profile {path}')
    return profile


def allows(value, wanted):
    """Whether a profile's allowlist value (a string, a list or "*") covers `wanted`."""
    values = value if isinstance(value, list) else [value]
    return wanted in values or '*' in values


def check_profile(profile, environment='Production', certificate=None, now=None):
    """Raise ProfileError unless the decoded profile authorizes the entitlements. Returns a warning or None."""
    if environment not in ENVIRONMENTS:
        raise ProfileError(f'The iCloud environment must be Production or Development, not {environment!r}')
    now = now or datetime.now(timezone.utc).replace(tzinfo=None)
    expiry = profile.get('ExpirationDate')
    if not isinstance(expiry, datetime):
        raise ProfileError('The profile has no expiry date')
    if expiry <= now:
        raise ProfileError(f'The profile expired on {expiry:%Y-%m-%d}')
    entitlements = profile.get('Entitlements')
    if not isinstance(entitlements, dict):
        raise ProfileError('The profile has no entitlements')
    teams = profile.get('TeamIdentifier')
    if (not isinstance(teams, list) or TEAM_ID not in teams
            or entitlements.get('com.apple.developer.team-identifier') != TEAM_ID):
        raise ProfileError(f'The profile is not for team {TEAM_ID}')
    if entitlements.get('com.apple.application-identifier') != APP_ID:
        raise ProfileError(f'The profile is not for the app ID {APP_ID}')
    for key, wanted in (('com.apple.developer.icloud-container-identifiers', CONTAINER),
                        ('com.apple.developer.icloud-services', 'CloudKit'),
                        ('com.apple.developer.icloud-container-environment', environment)):
        if not allows(entitlements.get(key), wanted):
            raise ProfileError(f'The profile does not allow {wanted} in {key}')
    if environment != 'Development' and profile.get('ProvisionsAllDevices') is not True:
        raise ProfileError('The profile is not a Developer ID profile')
    if certificate:
        if certificate.upper() not in certificate_sha1s(profile):
            raise ProfileError(f'The profile does not include the signing certificate {certificate.upper()}')
    if expiry - now < WARN_BEFORE_EXPIRY:
        return f'The profile expires on {expiry:%Y-%m-%d}; renew it soon'
    return None


def certificate_sha1s(profile):
    return {hashlib.sha1(data, usedforsecurity=False).hexdigest().upper()
            for data in profile.get('DeveloperCertificates', []) if isinstance(data, bytes)}


def load_sign_identity():
    spec = importlib.util.spec_from_file_location('sign_identity', Path(__file__).with_name('sign-identity.py'))
    sign_identity = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(sign_identity)
    return sign_identity


def listed_identity(listing, profile):
    """SHA-1 of the latest-expiring Developer ID identity in `listing` whose certificate the profile lists."""
    sign_identity = load_sign_identity()
    if not sign_identity.developer_id_identities(listing):
        raise ProfileError('No Developer ID Application identity in the keychain')
    listed = certificate_sha1s(profile)
    usable = [line for line in listing.splitlines()
              if any(sha1 in listed for sha1, _ in sign_identity.developer_id_identities(line))]
    if not usable:
        raise ProfileError('The profile lists none of the Developer ID certificates in the keychain')
    expiries = {}
    if len(usable) > 1:
        for _, name in sign_identity.developer_id_identities('\n'.join(usable)):
            expiries.update(sign_identity.certificate_expiries(name))
    return sign_identity.choose_identity('\n'.join(usable), expiries)


def resolve_identity(identity, listing):
    """SHA-1 of the team's Developer ID identity that `identity` (a name or SHA-1) names in `listing`."""
    sign_identity = load_sign_identity()
    matches = {sha1 for sha1, name in sign_identity.developer_id_identities(listing)
               if identity.upper() == sha1 or identity in name}
    if len(matches) != 1:
        problem = 'matches several certificates; use its SHA-1' if matches else 'is not one in the keychain'
        raise ProfileError(f'The Developer ID identity {identity!r} {problem}')
    return matches.pop()


def merged_entitlements(base, environment='Production'):
    return {**base, **icloud_entitlements(environment)}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('profile', type=Path)
    parser.add_argument('base', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('--environment', default='Production')
    parser.add_argument('--identity', default='', help='signing identity, a name or SHA-1')
    args = parser.parse_args(argv)
    try:
        profile = decode_profile(args.profile)
        # The profile first, so its own faults aren't reported as a certificate mismatch.
        check_profile(profile, args.environment)
        listing = subprocess.run(['security', 'find-identity', '-v', '-p', 'codesigning'],
                                 capture_output=True, text=True, timeout=30).stdout
        certificate = (resolve_identity(args.identity, listing) if args.identity
                       else listed_identity(listing, profile))
        warning = check_profile(profile, args.environment, certificate)
        with args.base.open('rb') as file:
            base = plistlib.load(file)
        with args.output.open('wb') as file:
            plistlib.dump(merged_entitlements(base, args.environment), file)
    except ProfileError as error:
        sys.exit(f'icloud-entitlements: {error}')
    if warning:
        print(f'icloud-entitlements: warning: {warning}', file=sys.stderr)
    print(certificate)


if __name__ == '__main__':
    main()
