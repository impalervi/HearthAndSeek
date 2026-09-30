"""Unit tests for Modules/Navigation.lua: Nav.ResolveWaypoint — picks a map that
accepts user waypoints and PROJECTS the point onto it through world coordinates
(coords are only valid on the map they were measured on). WoW's C_Map is
stubbed with a tiny fake hierarchy.

Run:  pytest Tests/test_navigation_waypoint.py -q
"""
import os

import pytest

lupa = pytest.importorskip("lupa")
from lupa import LuaRuntime

REPO = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# Fake hierarchy (uiMapID: parent, waypoint-capable?):
#   627  Legion Dalaran                  -> 619, waypoints OK
#   1164 Dazar'alor floor (no waypoints) -> 1163 (waypoints OK)
#        the floor covers the CENTER of its parent: world = 0.25 + v * 0.5
#   500  sub-map (no waypoints) -> 501 (waypoints OK but projection lands
#        OUT OF BOUNDS) -> 502 (waypoints OK, identity projection)
#   900  orphan (no waypoints, no parent)
STUBS = r"""
local MAPS = {
    [627]  = { parent = 619,  ok = true  },
    [619]  = { parent = 0,    ok = true  },
    [1164] = { parent = 1163, ok = false },
    [1163] = { parent = 875,  ok = true  },
    [875]  = { parent = 0,    ok = true  },
    [500]  = { parent = 501,  ok = false },
    [501]  = { parent = 502,  ok = true  },
    [502]  = { parent = 0,    ok = true  },
    [900]  = { parent = 0,    ok = false },
}
function CreateVector2D(x, y)
    return { x = x, y = y, GetXY = function(self) return self.x, self.y end }
end
C_Map = {
    CanSetUserWaypointOnMap = function(id) return MAPS[id] ~= nil and MAPS[id].ok end,
    GetMapInfo = function(id)
        local m = MAPS[id]
        return m and { mapID = id, parentMapID = m.parent } or nil
    end,
    GetWorldPosFromMapPos = function(id, v)
        if id == 1164 then return 875, CreateVector2D(0.25 + v.x * 0.5, 0.25 + v.y * 0.5) end
        if id == 500  then return 7,   CreateVector2D(v.x, v.y) end
        return nil
    end,
    GetMapPosFromWorldPos = function(cont, w, target)
        if target == 501 then return 501, CreateVector2D(w.x + 5, w.y) end   -- out of bounds
        return target, CreateVector2D(w.x, w.y)                               -- identity
    end,
}
"""


@pytest.fixture
def nav():
    lua = LuaRuntime(unpack_returned_tuples=True)
    lua.execute(STUBS)
    ns = lua.table()
    with open(os.path.join(REPO, "Modules", "Navigation.lua"), encoding="utf-8") as fh:
        src = fh.read()
    lua.eval("function(s,n) return assert((loadstring or load)(s,n)) end")(
        src, "@Navigation.lua")("HearthAndSeek", ns)

    def resolve(m, x, y):
        r = ns.Navigation.ResolveWaypoint(m, x, y)
        return tuple(round(v, 4) if isinstance(v, float) else v for v in r) if isinstance(r, tuple) else r
    return resolve, lua


def test_waypoint_capable_map_used_as_is(nav):
    # Legion Dalaran: the Swamp-of-Sorrows bug case — stay on 627 with the
    # original coordinates.
    resolve, _ = nav
    assert resolve(627, 67.5, 33.9) == (627, 67.5, 33.9)


def test_floor_is_projected_onto_parent_not_copied(nav):
    # Floor (40, 60) sits at parent (45, 55) — copying (40, 60) across would be
    # a different spot.
    resolve, _ = nav
    assert resolve(1164, 40, 60) == (1163, 45.0, 55.0)


def test_out_of_bounds_projection_climbs_to_next_ancestor(nav):
    resolve, _ = nav
    assert resolve(500, 30, 70) == (502, 30.0, 70.0)


def test_no_capable_ancestor_returns_nil(nav):
    resolve, _ = nav
    assert resolve(900, 10, 10) is None


def test_normalized_input_accepted(nav):
    resolve, _ = nav
    assert resolve(627, 0.5, 0.25) == (627, 50.0, 25.0)


def test_missing_args_or_api_is_nil_not_error(nav):
    resolve, lua = nav
    assert resolve(None, 1, 2) is None
    assert resolve(627, None, 2) is None
    lua.execute("C_Map.CanSetUserWaypointOnMap = nil")
    assert resolve(627, 67.5, 33.9) is None
