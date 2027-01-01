#!/usr/bin/env python3
"""Adds a release to appcast.xml, the feed Muffle's updater (Sparkle) reads.

Usage: update-appcast.py <version> <build> <dmg path> '<sign_update output>'
                         [--min-system 15.0] [--hardware-req arm64]

The signature output is what Sparkle's sign_update prints for the DMG:
    sparkle:edSignature="..." length="..."
The release notes come from that version's section of CHANGELOG.md. A rebuilt version replaces
its earlier entry while preserving all older releases untouched.
"""
import argparse
import html
import plistlib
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


def default_min_system(root_dir: Path) -> str:
    plist_path = root_dir / "Resources" / "Info.plist"
    if plist_path.is_file() and plist_path.stat().st_size > 0:
        with plist_path.open("rb") as f:
            plist = plistlib.load(f)
        val = plist.get("LSMinimumSystemVersion")
        if isinstance(val, str) and val.strip():
            return val.strip()
    sys.exit("missing --min-system and Resources/Info.plist has no LSMinimumSystemVersion")


def main() -> None:
    parser = argparse.ArgumentParser(description="Update Sparkle appcast.xml for a Muffle release.")
    parser.add_argument("version")
    parser.add_argument("build")
    parser.add_argument("dmg")
    parser.add_argument("signature")
    parser.add_argument("--min-system", dest="min_system", default=None)
    parser.add_argument("--hardware-req", dest="hardware_req", default=None)
    args = parser.parse_args()

    version, build, dmg, signature = args.version, args.build, args.dmg, args.signature
    if not re.fullmatch(r"\d+\.\d+\.\d+", version) or not build.isdigit():
        sys.exit(f"bad version {version!r} or build {build!r}")
    match = re.fullmatch(r'\s*sparkle:edSignature="([A-Za-z0-9+/=]+)" length="(\d+)"\s*', signature)
    if not match:
        sys.exit(f"unexpected sign_update output: {signature!r}")
    ed_signature, length = match.groups()

    root_dir = Path(__file__).resolve().parent.parent
    min_system = args.min_system if args.min_system is not None else default_min_system(root_dir)
    if not re.fullmatch(r"\d+\.\d+(?:\.\d+)?", min_system):
        sys.exit(f"bad --min-system value: {min_system!r}")
    hardware_req = args.hardware_req
    if hardware_req is not None and hardware_req != "arm64":
        sys.exit(f"bad --hardware-req value: {hardware_req!r} (Sparkle 2.10 supports only 'arm64')")

    # Independently enforce Apple Silicon macOS 15+ gating for Muffle 0.4.0+ regardless of caller (A-S5-13).
    ver_tuple = tuple(int(p) for p in version.split("."))
    min_os_tuple = tuple(int(p) for p in min_system.split("."))
    if ver_tuple >= (0, 4, 0):
        if min_os_tuple < (15, 0):
            sys.exit(f"Muffle {version} requires --min-system >= 15.0, got {min_system!r}")
        if hardware_req != "arm64":
            sys.exit(f"Muffle {version} requires --hardware-req arm64, got {hardware_req!r}")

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
    ET.SubElement(item, f"{S}minimumSystemVersion").text = min_system
    if hardware_req is not None:
        ET.SubElement(item, f"{S}hardwareRequirements").text = hardware_req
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

    # Check the result before saving: exact entry, signature, min_system, and hardwareRequirements.
    check = ET.fromstring(text).find("channel")
    mine = [i for i in check.findall("item") if i.findtext(f"{S}version") == build]
    if len(mine) != 1 or mine[0].find("enclosure").get(f"{S}edSignature") != ed_signature:
        sys.exit("appcast check failed: entry missing or duplicated")
    if mine[0].findtext(f"{S}minimumSystemVersion") != min_system:
        sys.exit("appcast check failed: minimumSystemVersion mismatch")
    if hardware_req is not None and mine[0].findtext(f"{S}hardwareRequirements") != hardware_req:
        sys.exit("appcast check failed: hardwareRequirements mismatch")
    feed.write_text(text)
    print(f"appcast.xml: Muffle {version} (build {build}, macOS {min_system}+, hw={hardware_req or 'any'}), {len(check.findall('item'))} entries")


if __name__ == "__main__":
    main()
