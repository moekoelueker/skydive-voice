# dmgbuild settings for the Skydive Voice disk image. Used only by scripts/make-dmg.sh, which passes
#   -D app=<path to the .app> -D background=<dmg-background.png> -D layout=<dmg-layout.json>
# (dmg-background@2x.png next to it is picked up automatically). dmgbuild writes the .DS_Store and the
# background itself, so no Finder window is opened or scripted.
import json

with open(defines['layout']) as _handle:
    _layout = json.load(_handle)
_window = _layout['window']

APP_NAME = defines.get('app_name', 'Skydive Voice.app')

format = 'UDZO'
files = [(defines['app'], APP_NAME)]
symlinks = {'Applications': '/Applications'}
background = defines['background']

default_view = 'icon-view'
show_icon_preview = False
show_status_bar = False
show_tab_view = False
show_toolbar = False
show_pathbar = False
show_sidebar = False
window_rect = ((_window['x'], _window['y']), (_window['width'], _window['height']))

arrange_by = None
grid_offset = (0, 0)
grid_spacing = 100
scroll_position = (0, 0)
label_pos = 'bottom'
text_size = _layout['text_size']
icon_size = _layout['icon_size']
icon_locations = {
    APP_NAME: (_layout['app_icon']['x'], _layout['app_icon']['y']),
    'Applications': (_layout['applications_icon']['x'], _layout['applications_icon']['y']),
}
