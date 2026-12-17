#!/usr/bin/env python3
"""Writes a one-item Sparkle appcast. scripts/release.sh and rehearse-update.sh call it.

appcast.py --version 1.0.0 --build 5 --url <enclosure> --length N --signature <b64>
           [--notes notes.txt] [--history <notes folder>] [--critical] --output appcast.xml

The feed holds one item, the newest release, so a copy on any older version updates straight
to it (no stepping through the versions in between).

--notes is that release's notes file (docs/release-notes/README.md): line 1 sums the release up,
the other non-empty lines are its items. The item's description is "What's new in VERSION" with
those items; with --history, then "Earlier updates" with up to three older VERSION.txt files from
that folder, newest first, each as its version and line 1.

--critical adds a top-level <sparkle:criticalUpdate/> to the item, which Sparkle 2 reads as
SUAppcastItem.criticalUpdate (SUAppcastItem.h:345-354).
"""
import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import html
import os
import re
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', SPARKLE)
EARLIER = 3


def version_key(version):
    return tuple(int(part) for part in version.split('.'))


def read_notes(path):
    """(summary, items) of a notes file: line 1, then the other non-empty lines (or line 1 alone)."""
    with open(path, encoding='utf-8') as f:
        lines = [line.strip(' -*\t') for line in f.read().splitlines() if line.strip(' -*\t')]
    if not lines:
        raise SystemExit('release notes are empty: %s' % path)
    return lines[0], (lines[1:] or lines[:1])


def earlier(folder, version):
    """[(version, summary)] of up to three notes files in folder older than version, newest first."""
    found = []
    for name in os.listdir(folder):
        match = re.fullmatch(r'(\d+\.\d+\.\d+)\.txt', name)
        if match and version_key(match.group(1)) < version_key(version):
            found.append(match.group(1))
    found.sort(key=version_key, reverse=True)
    return [(v, read_notes(os.path.join(folder, v + '.txt'))[0]) for v in found[:EARLIER]]


def description(version, notes, history):
    items = read_notes(notes)[1] if notes else ['Skydive Voice ' + version + '.']
    text = lambda s: html.escape(s, quote=False)
    out = '<h3>What\'s new in %s</h3><ul>%s</ul>' % (text(version), ''.join('<li>%s</li>' % text(i) for i in items))
    older = earlier(history, version) if history else []
    if older:
        out += '<h3>Earlier updates</h3><ul>%s</ul>' % ''.join('<li>%s: %s</li>' % (text(v), text(s)) for v, s in older)
    return out


def main():
    p = argparse.ArgumentParser()
    for name in ['version', 'build', 'url', 'length', 'signature', 'output']:
        p.add_argument('--' + name, required=True)
    p.add_argument('--notes')
    p.add_argument('--history')
    p.add_argument('--link', default='https://github.com/moekoelueker/skydive-voice')
    p.add_argument('--minimum', default='26.0')
    p.add_argument('--critical', action='store_true')
    a = p.parse_args()
    if not re.fullmatch(r'\d+\.\d+\.\d+', a.version) or not a.build.isdigit() or not a.length.isdigit():
        raise SystemExit('invalid version, build or length')
    if not a.url.startswith(('https://', 'http://127.0.0.1:')):
        raise SystemExit('the enclosure must use HTTPS')
    if a.history and not os.path.isdir(a.history):
        raise SystemExit('no release notes folder: %s' % a.history)
    rss = ET.Element('rss', {'version': '2.0'})
    channel = ET.SubElement(rss, 'channel')
    ET.SubElement(channel, 'title').text = 'Skydive Voice updates'
    ET.SubElement(channel, 'link').text = a.link
    ET.SubElement(channel, 'description').text = 'Updates for Skydive Voice.'
    ET.SubElement(channel, 'language').text = 'en'
    item = ET.SubElement(channel, 'item')
    ET.SubElement(item, 'title').text = 'Skydive Voice ' + a.version
    ET.SubElement(item, 'pubDate').text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, 'description').text = description(a.version, a.notes, a.history)
    for tag, value in [('version', a.build), ('shortVersionString', a.version),
                       ('minimumSystemVersion', a.minimum), ('hardwareRequirements', 'arm64')]:
        ET.SubElement(item, '{%s}%s' % (SPARKLE, tag)).text = value
    if a.critical:
        ET.SubElement(item, '{%s}criticalUpdate' % SPARKLE)
    ET.SubElement(item, 'enclosure', {'url': a.url, 'length': a.length, 'type': 'application/octet-stream',
                                      '{%s}edSignature' % SPARKLE: a.signature})
    ET.indent(rss)
    with open(a.output, 'wb') as f:
        f.write(ET.tostring(rss, encoding='utf-8', xml_declaration=True) + b'\n')


if __name__ == '__main__':
    main()
