"""Finder layout for dmgbuild. Coordinates are in points from the top left."""

format = "UDZO"
files = [defines["app"]]
symlinks = {"Applications": "/Applications"}
icon = defines["icon"]
background = defines["background"]
window_rect = ((180, 180), (640, 344))
default_view = "icon-view"
icon_locations = {"SeaDive.app": (155, 190), "Applications": (485, 190)}
icon_size = 116
text_size = 14
