#!/usr/bin/env python3
"""scripts/rehearsal-baseline.py <dist folder> <Info.plist> [<live version> <live build>]

Prints "<source commit> <version> <build>" of the release the update rehearsal starts from:
the one users have now.

- With the live version and build (scripts/publish-update.sh passes the ones of the live feed it
  verified): dist/<live version>/release.json, which must name that build.
- Without them (scripts/rehearse-update.sh run on its own): the highest dist/<version>/release.json
  whose version is below Info.plist's CFBundleShortVersionString.

Only a manifest that is notarized ("notarized": true), sits in the folder named after its version,
was built from a clean tree and names a full source commit counts. A dry run's prepare-only output
(not notarized) and the release being published (not below Info.plist's version) never do, so a
dry run or a resume cannot move the baseline. Exits 1 with one line that says why when there is
no such manifest."""
import glob
import json
import os
import plistlib
import re
import sys


def version_key(value):
    if not isinstance(value, str) or not re.fullmatch(r'\d+\.\d+\.\d+', value):
        return None
    return tuple(int(part) for part in value.split('.'))


def check(path, current, current_text):
    """(version key, manifest, None) for a usable manifest, or (None, None, why not)."""
    try:
        with open(path) as f:
            manifest = json.load(f)
    except Exception:
        return None, None, 'cannot be read'
    if not isinstance(manifest, dict):
        return None, None, 'is not a release manifest'
    key = version_key(manifest.get('version'))
    if key is None:
        return None, None, 'names no x.y.z version'
    if os.path.basename(os.path.dirname(path)) != manifest['version']:
        return None, None, 'is not in the folder named after its version'
    if manifest.get('notarized') is not True:
        return None, None, 'is not notarized (a dry run or a prepare-only build)'
    if manifest.get('sourceDirty') is True:
        return None, None, 'was built from a tree with uncommitted changes'
    if not re.fullmatch(r'[0-9a-f]{40}', str(manifest.get('sourceCommit', ''))):
        return None, None, 'names no full source commit'
    if key >= current:
        return None, None, "is not older than Info.plist's version %s" % current_text
    return key, manifest, None


def main():
    args = sys.argv[1:]
    if len(args) not in (2, 4):
        sys.exit('Usage: scripts/rehearsal-baseline.py <dist folder> <Info.plist> [<live version> <live build>]')
    dist, info = args[:2]
    try:
        with open(info, 'rb') as f:
            current_text = plistlib.load(f).get('CFBundleShortVersionString')
    except Exception as error:
        sys.exit('cannot read %s: %s' % (info, error))
    current = version_key(current_text)
    if current is None:
        sys.exit('%s has no x.y.z CFBundleShortVersionString' % info)

    if len(args) == 4:
        version, build = args[2:]
        path = os.path.join(dist, version, 'release.json')
        if not os.path.isfile(path):
            sys.exit('no %s for the live release %s (build %s). Copy that folder from the Mac that '
                     'published %s; its sourceCommit is what users run now.' % (path, version, build, version))
        _, manifest, problem = check(path, current, current_text)
        if problem:
            sys.exit('%s %s' % (path, problem))
        if str(manifest.get('build')) != build:
            sys.exit('%s is build %s, but the live feed offers build %s' % (path, manifest.get('build'), build))
        print(manifest['sourceCommit'], manifest['version'], manifest['build'])
        return

    best = None
    for path in sorted(glob.glob(os.path.join(dist, '*', 'release.json'))):
        key, manifest, problem = check(path, current, current_text)
        if problem is None and (best is None or key > best[0]):
            best = (key, manifest)
    if best is None:
        sys.exit('no notarized %s/<version>/release.json older than %s here: pass --from-ref '
                 "<the live release's source commit>" % (dist.rstrip('/'), current_text))
    print(best[1]['sourceCommit'], best[1]['version'], best[1]['build'])


if __name__ == '__main__':
    main()
