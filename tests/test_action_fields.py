"""The mod's parser (mod/scripts/brain.lua) drops any field it doesn't list, silently. In-game
self-tests call skills directly and can't see that, so compare the two lists here."""
import re
from pathlib import Path

from bridge import schema
from bridge.factorio import api

BRAIN = (Path(__file__).parent.parent / "mod/scripts/brain.lua").read_text(encoding="utf-8")


def _lua_list(name):
    return set(re.findall(r'"(\w+)"', re.search(name + r"\s*=\s*\{(.*?)\}", BRAIN, re.S).group(1)))


def test_every_schema_field_reaches_the_mod():
    kept = {"items"}
    for name in ("STRING_FIELDS", "NUMBER_FIELDS", "POSITION_FIELDS", "BOOL_FIELDS", "ID_FIELDS"):
        kept |= _lua_list(name)
    wanted = set()
    for table in (schema.OPTIONAL, api.SKILLS):
        for fields in table.values():
            wanted |= set(fields)
    assert wanted - kept == set()
