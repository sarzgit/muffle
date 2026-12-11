# dmgbuild settings for Muffle's release disk image. Used by scripts/package-release.sh:
#   dmgbuild -s scripts/dmg-settings.py -D app=build/Muffle.app -D background=Resources/dmg-background.tiff Muffle out.dmg
import os

app = defines["app"]  # noqa: F821 (provided by dmgbuild)

format = "UDZO"
filesystem = "HFS+"
files = [app]
symlinks = {"Applications": "/Applications"}

# Matches the arrow in scripts/DMGBackground.swift.
background = defines["background"]  # noqa: F821
window_rect = ((200, 120), (600, 380))
icon_size = 112
text_size = 13
icon_locations = {
    os.path.basename(app): (160, 180),
    "Applications": (440, 180),
}

show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
default_view = "icon-view"
include_icon_view_settings = True
