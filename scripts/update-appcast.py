#!/usr/bin/env python3
"""Adds a release to appcast.xml, the feed Muffle's updater (Sparkle) reads.

Usage: update-appcast.py <version> <build> <dmg path> '<sign_update output>'

The signature output is what Sparkle's sign_update prints for the DMG:
    sparkle:edSignature="..." length="..."
The release notes come from that version's section of CHANGELOG.md. A rebuilt version replaces
its earlier entry. The feed is parsed and rewritten as XML, then checked before it's saved.
"""
import html
import re
import sys
import xml.etree.ElementTree as ET
from email.utils import formatdate
from pathlib import Path

SPARKLE = "http://www.andymatuschak.org/xml-namespaces/sparkle"
ET.register_namespace("sparkle", SPARKLE)
S = f"{{{SPARKLE}}}"
REPO = "https://github.com/sarzgit/muffle"
FEED_URL = "https://raw.githubusercontent.com/sarzgit/muffle/main/appcast.xml"

version, build, dmg, signature = sys.argv[1:5]
if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not build.isdigit():
    sys.exit(f"bad version {version!r} or build {build!r}")
match = re.fullmatch(r'\s*sparkle:edSignature="([A-Za-z0-9+/=]+)" length="(\d+)"\s*', signature)
if not match:
    sys.exit(f"unexpected sign_update output: {signature!r}")
ed_signature, length = match.groups()

root_dir = Path(__file__).resolve().parent.parent
feed = root_dir / "appcast.xml"

changelog = (root_dir / "CHANGELOG.md").read_text()
section = re.search(rf"^## {re.escape(version)}(?:[ \t][^\n]*)?\n(.*?)(?=^## |\Z)", changelog, re.M | re.S)
if not section:
    sys.exit(f"CHANGELOG.md has no section for version {version}")
bullets = [line[2:].strip() for line in section.group(1).splitlines() if line.startswith("- ")]
if not bullets:
    sys.exit(f"CHANGELOG.md section for version {version} has no bullet items")
notes = "<ul>" + "".join(f"<li>{html.escape(b)}</li>" for b in bullets) + "</ul>"

if feed.exists():
    tree = ET.parse(feed)
    rss = tree.getroot()
else:
    rss = ET.Element("rss", {"version": "2.0"})
    channel = ET.SubElement(rss, "channel")
    ET.SubElement(channel, "title").text = "Muffle"
    ET.SubElement(channel, "link").text = FEED_URL
    ET.SubElement(channel, "language").text = "en"
    tree = ET.ElementTree(rss)
channel = rss.find("channel")

# Sparkle compares build numbers. A rebuild may reuse its own current number only.
for item in channel.findall("item"):
    same_version = item.findtext(f"{S}shortVersionString") == version
    previous = int(item.findtext(f"{S}version"))
    if previous > int(build) or (previous == int(build) and not same_version):
        sys.exit(f"Build {build} must be newer than existing build {previous}")
    if same_version:
        channel.remove(item)

item = ET.Element("item")
ET.SubElement(item, "title").text = f"Muffle {version}"
ET.SubElement(item, "pubDate").text = formatdate(usegmt=True)
ET.SubElement(item, f"{S}version").text = build
ET.SubElement(item, f"{S}shortVersionString").text = version
ET.SubElement(item, f"{S}minimumSystemVersion").text = "14.0"
ET.SubElement(item, "description").text = notes
ET.SubElement(item, f"{S}fullReleaseNotesLink").text = f"{REPO}/releases/tag/v{version}"
ET.SubElement(item, "enclosure", {
    "url": f"{REPO}/releases/download/v{version}/{Path(dmg).name}",
    "type": "application/octet-stream",
    f"{S}edSignature": ed_signature,
    "length": length,
})
# Newest first, after the channel's own fields.
first_item = next((i for i, child in enumerate(channel) if child.tag == "item"), len(channel))
channel.insert(first_item, item)

ET.indent(tree, space="    ")
text = ET.tostring(rss, encoding="unicode", xml_declaration=False)
text = '<?xml version="1.0" encoding="utf-8"?>\n' + text + "\n"

# Check the result before saving: exactly one entry for this build, with this signature.
check = ET.fromstring(text).find("channel")
mine = [i for i in check.findall("item") if i.findtext(f"{S}version") == build]
if len(mine) != 1 or mine[0].find("enclosure").get(f"{S}edSignature") != ed_signature:
    sys.exit("appcast check failed: entry missing or duplicated")
feed.write_text(text)
print(f"appcast.xml: Muffle {version} (build {build}), {len(check.findall('item'))} entries")
