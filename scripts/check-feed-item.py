#!/usr/bin/env python3
"""scripts/check-feed-item.py <signed feed part> <release.json>

The feed's one item must describe exactly the release in release.json: build, version,
minimum system, enclosure URL, length and EdDSA signature, and the critical flag
(<sparkle:criticalUpdate/> as a direct child of <item>, SUAppcastItem.h:346-354) present exactly
when release.json says "critical": true, and none anywhere in the item otherwise. A release.json
without "critical" (1.0.0) counts as not critical.
scripts/verify-release.sh runs it on the published feed; scripts/publish-update.sh on the
built one. Prints each difference and exits 1, or exits 0 when everything matches."""
import json
import sys
import xml.etree.ElementTree as ET

S = '{http://www.andymatuschak.org/xml-namespaces/sparkle}'

def placement(item):
    """Where the item says it is critical. appcast.py writes a direct child of <item>. Sparkle 2
    also reads one inside <sparkle:tags> (SUAppcastItem.h:350), so a nested one is never the
    form a critical release must have, and makes a release that is not critical critical."""
    if item.find(S + 'criticalUpdate') is not None:
        return 'top level'
    return 'nested' if item.find('.//' + S + 'criticalUpdate') is not None else 'absent'

def main():
    if len(sys.argv) != 3:
        sys.exit('Usage: scripts/check-feed-item.py <appcast.xml> <release.json>')
    path, manifest = sys.argv[1:]
    try:
        release = json.load(open(manifest))
        items = ET.parse(path).getroot().findall('channel/item')
    except Exception as error:
        sys.exit('cannot read the feed or the manifest: %s' % error)
    if len(items) != 1:
        sys.exit('the feed has %d items, expected 1' % len(items))
    item = items[0]
    enclosure = item.find('enclosure')
    if enclosure is None:
        sys.exit('the feed item has no enclosure')
    critical = release.get('critical', False)
    if not isinstance(critical, bool):
        sys.exit('release.json "critical" must be true or false')
    checks = {
        'version': (item.findtext(S + 'version'), str(release['build'])),
        'shortVersionString': (item.findtext(S + 'shortVersionString'), release['version']),
        'minimumSystemVersion': (item.findtext(S + 'minimumSystemVersion'), '26.0'),
        'enclosure url': (enclosure.get('url'), release['downloadURL']),
        'enclosure length': (enclosure.get('length'), str(release['length'])),
        'edSignature': (enclosure.get(S + 'edSignature'), release['edSignature']),
        'criticalUpdate': (placement(item), 'top level' if critical else 'absent'),
    }
    bad = {k: v for k, v in checks.items() if v[0] != v[1]}
    for k, (got, want) in bad.items():
        print('%s: %r != %r' % (k, got, want), file=sys.stderr)
    sys.exit(1 if bad else 0)

if __name__ == '__main__':
    main()
