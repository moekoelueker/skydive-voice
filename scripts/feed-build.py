"""scripts/feed-build.py <appcast.xml>: prints the highest build (sparkle:version) in a feed.

Every item must name its build, as a <sparkle:version> child or a sparkle:version attribute
on its enclosure; a missing or non-numeric build, or a feed without items, fails instead of
counting as 0 (Neon P2-4)."""
import sys
import xml.etree.ElementTree as ET

S = "{http://www.andymatuschak.org/xml-namespaces/sparkle}"
items = list(ET.parse(sys.argv[1]).getroot().iter("item"))
if not items:
    sys.exit("the feed has no items")
builds = []
for item in items:
    value = item.findtext(S + "version")
    enclosure = item.find("enclosure")
    if value is None and enclosure is not None:
        value = enclosure.attrib.get(S + "version")
    if value is None or not value.strip().isdigit():
        sys.exit("an item has no numeric sparkle:version")
    builds.append(int(value))
print(max(builds))
