#!/usr/bin/env python3
"""Writes a one-item Sparkle appcast. scripts/release.sh and rehearse-update.sh call it.

appcast.py --version 1.0.0 --build 5 --url <enclosure> --length N --signature <b64>
           [--notes notes.txt] [--title "Skydive Voice updates"] --output appcast.xml
"""
import argparse
from datetime import datetime, timezone
from email.utils import format_datetime
import html
import re
import xml.etree.ElementTree as ET

SPARKLE = 'http://www.andymatuschak.org/xml-namespaces/sparkle'
ET.register_namespace('sparkle', SPARKLE)

def main():
    p = argparse.ArgumentParser()
    for name in ['version', 'build', 'url', 'length', 'signature', 'output']:
        p.add_argument('--' + name, required=True)
    p.add_argument('--notes')
    p.add_argument('--link', default='https://github.com/moekoelueker/skydive-voice')
    p.add_argument('--minimum', default='26.0')
    a = p.parse_args()
    if not re.fullmatch(r'\d+\.\d+\.\d+', a.version) or not a.build.isdigit() or not a.length.isdigit():
        raise SystemExit('invalid version, build or length')
    if not a.url.startswith(('https://', 'http://127.0.0.1:')):
        raise SystemExit('the enclosure must use HTTPS')
    lines = [l.strip(' -*\t') for l in open(a.notes).read().splitlines() if l.strip()] if a.notes else \
        ['Skydive Voice ' + a.version + '.']
    notes = '<ul>' + ''.join('<li>' + html.escape(l) + '</li>' for l in lines) + '</ul>'
    rss = ET.Element('rss', {'version': '2.0'})
    channel = ET.SubElement(rss, 'channel')
    ET.SubElement(channel, 'title').text = 'Skydive Voice updates'
    ET.SubElement(channel, 'link').text = a.link
    ET.SubElement(channel, 'description').text = 'Updates for Skydive Voice.'
    ET.SubElement(channel, 'language').text = 'en'
    item = ET.SubElement(channel, 'item')
    ET.SubElement(item, 'title').text = 'Skydive Voice ' + a.version
    ET.SubElement(item, 'pubDate').text = format_datetime(datetime.now(timezone.utc))
    ET.SubElement(item, 'description').text = notes
    for tag, value in [('version', a.build), ('shortVersionString', a.version),
                       ('minimumSystemVersion', a.minimum), ('hardwareRequirements', 'arm64')]:
        ET.SubElement(item, '{%s}%s' % (SPARKLE, tag)).text = value
    ET.SubElement(item, 'enclosure', {'url': a.url, 'length': a.length, 'type': 'application/octet-stream',
                                      '{%s}edSignature' % SPARKLE: a.signature})
    ET.indent(rss)
    with open(a.output, 'wb') as f:
        f.write(ET.tostring(rss, encoding='utf-8', xml_declaration=True) + b'\n')

if __name__ == '__main__':
    main()
