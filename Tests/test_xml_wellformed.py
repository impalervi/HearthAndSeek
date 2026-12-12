"""Every shipped .xml file must be well-formed XML.

WoW silently skips a template file that fails to parse, taking every template
in it down with it (e.g. a "--" inside an XML comment made
HearthAndSeekVendorPinTemplate vanish: zero map pins, no Lua error).

Run:  pytest Tests/test_xml_wellformed.py -q
"""
import glob
import os
import xml.dom.minidom

import pytest

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

_SKIP_DIRS = {"tools", "libs"}   # third-party / dev-only, not ours to police

XML_FILES = sorted(
    p for p in glob.glob(os.path.join(REPO, "**", "*.xml"), recursive=True)
    if not _SKIP_DIRS & {part.lower() for part in
                         os.path.relpath(p, REPO).split(os.sep)[:-1]}
)


@pytest.mark.parametrize("path", XML_FILES,
                         ids=lambda p: os.path.relpath(p, REPO))
def test_xml_is_well_formed(path):
    with open(path, "rb") as fh:
        xml.dom.minidom.parseString(fh.read())


def test_vendor_pin_template_wires_only_onload():
    """MapCanvasMixin:AcquirePin asserts a pin template defines no
    OnEnter/OnLeave (the canvas wires mouse scripts to the mixin itself);
    declaring them aborted the pin loop and dropped pins."""
    path = os.path.join(REPO, "UI", "CatalogTemplates.xml")
    with open(path, "rb") as fh:
        dom = xml.dom.minidom.parseString(fh.read())
    for frame in dom.getElementsByTagName("Frame"):
        if frame.getAttribute("name") != "HearthAndSeekVendorPinTemplate":
            continue
        scripts = [n.tagName for s in frame.getElementsByTagName("Scripts")
                   for n in s.childNodes if n.nodeType == n.ELEMENT_NODE]
        assert scripts == ["OnLoad"]
        return
    pytest.fail("HearthAndSeekVendorPinTemplate not found")
