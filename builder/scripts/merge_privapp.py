#!/usr/bin/env python3
"""Merge privapp-permissions whitelists.

Usage: merge_privapp.py <stock.xml> <new.xml> <output.xml>

Android 9 refuses to finish booting when an app in priv-app requests a
privileged permission that no whitelist grants. Replacing the stock whitelist
can drop entries that the remaining stock apps still need, so the output holds
everything in <new.xml> plus every stock entry missing from it.
"""
import sys
import xml.etree.ElementTree as ET


def entry_key(entry):
    # Both <permission> and <deny-permission> count as a decision on a name.
    return entry.get("name")


def main():
    stock_path, new_path, out_path = sys.argv[1:4]
    stock = ET.parse(stock_path).getroot()
    tree = ET.parse(new_path)
    root = tree.getroot()

    packages = {}
    for node in root.iter("privapp-permissions"):
        packages.setdefault(node.get("package"), []).append(node)

    added = []
    for node in stock.iter("privapp-permissions"):
        package = node.get("package")
        targets = packages.get(package)
        if targets is None:
            target = ET.SubElement(root, "privapp-permissions", {"package": package})
            packages[package] = [target]
            targets = [target]
        known = {entry_key(e) for t in targets for e in t}
        for entry in node:
            if entry_key(entry) not in known:
                targets[0].append(entry)
                known.add(entry_key(entry))
                added.append(f"{package}: {entry_key(entry)}")

    tree.write(out_path, encoding="utf-8", xml_declaration=True)
    print(f"   kept {len(added)} stock privileged permissions")
    for line in added:
        print(f"     {line}")


if __name__ == "__main__":
    main()
