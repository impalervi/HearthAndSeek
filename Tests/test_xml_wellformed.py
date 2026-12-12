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

XML_FILES = sorted(
    p for p in glob.glob(os.path.join(REPO, "**", "*.xml"), recursive=True)
    if os.sep + "Tools" + os.sep not in p and os.sep + "Libs" + os.sep not in p
)


@pytest.mark.parametrize("path", XML_FILES,
                         ids=lambda p: os.path.relpath(p, REPO))
def test_xml_is_well_formed(path):
    with open(path, "rb") as fh:
        xml.dom.minidom.parseString(fh.read())
