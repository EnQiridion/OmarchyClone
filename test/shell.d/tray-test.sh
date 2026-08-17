#!/bin/bash

set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/base-test.sh"

run_node_test "tray model helpers" <<'JS'
const tray = requireFromRoot('shell/plugins/bar/widgets/TrayModel.js')

assert(tray.itemNamed({ id: 'dropbox-client' }, 'dropbox'), 'tray matches item ids')
assert(tray.itemNamed({ title: 'Dropbox' }, 'dropbox'), 'tray matches item titles')
assert(tray.itemNamed({ tooltipTitle: 'LocalSend' }, 'localsend'), 'tray matches item tooltips')
assert(!tray.itemNamed({ id: 'nextcloud' }, 'dropbox'), 'tray ignores items named for something else')

assert(tray.iconIsMonochrome('audio-volume-high-symbolic'), 'tray recolors -symbolic icons')
assert(tray.iconIsMonochrome('steam_tray_mono'), 'tray recolors _mono icons')
assert(tray.iconIsMonochrome('nm-signal-100-mono'), 'tray recolors -mono icons')
assert(tray.iconIsMonochrome('steam_tray_mono?path=/home/u/.local/share/Steam/public'), 'tray ignores the path suffix when detecting monochrome icons')
assert(!tray.iconIsMonochrome('teams-for-linux'), 'tray leaves full-color icons alone')
assert(!tray.iconIsMonochrome('monochrome-photos'), 'tray only matches the mono suffix, not the word anywhere')
assert(!tray.iconIsMonochrome(''), 'tray treats a missing icon as non-monochrome')

const layout = {
  left: [{ id: 'omarchy.menu' }],
  center: [],
  right: [{ id: 'omarchy.dropbox' }, { id: 'omarchy.tray' }]
}

assert(tray.layoutHasWidget(layout, 'omarchy.dropbox'), 'tray finds dedicated dropbox widget in layout')
assert(tray.ownedByOmarchy({ id: 'dropbox' }, layout), 'tray suppresses dropbox when dedicated widget is in bar')
assert(!tray.ownedByOmarchy({ id: 'dropbox' }, { left: [], center: [], right: [] }), 'tray keeps dropbox when dedicated widget is absent')
assert(tray.ownedByOmarchy({ id: 'qlBCprNUqU', title: 'localsend' }, { left: [], center: [], right: [] }), 'tray suppresses localsend regardless of layout')
assert(!tray.ownedByOmarchy({ id: 'nextcloud' }, layout), 'tray keeps unrelated tray items')
JS
