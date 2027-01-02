#!/bin/bash
# AMP Co-op runtime, installing the server from the official GitHub releases.
set +x
set -euo pipefail
umask 077
ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SCRIPT=mount-and-blade2-coop-github.sh
REPO=https://github.com/Bannerlord-Coop-Team/BannerlordCoop

die() { printf '[coop] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[coop] %s\n' "$*"; }

settings() {
    mkdir -p -- "$ROOT/data"
    if [[ ! -f "$ROOT/data/server-config.json" ]]; then
        printf '%s\n' '{"port":4200,"saveName":"saveauto1","autosaveMinutes":5,"password":"","logFile":true,"steam":false}' > "$ROOT/data/server-config.json"
    fi
    chmod 600 "$ROOT/data/server-config.json"
    jq -e 'type == "object" and
      ((.saveName // "saveauto1") | type == "string" and test("^[A-Za-z0-9_-]{1,80}$")) and
      ((.autosaveMinutes // 5) | type == "number" and floor == . and . >= 1 and . <= 1440) and
      ((has("steam") | not) or (.steam | type == "boolean")) and
      ((has("password") | not) or (.password | type == "string"))' \
      "$ROOT/data/server-config.json" >/dev/null || die 'Invalid data/server-config.json; check save name, autosave, Steam flag and password type'
}

on_9p_share() {
    [[ "$(stat -f -c %T "$ROOT" 2>/dev/null)" == v9fs ]]
}

# On Windows hosts the instance folder is a Docker Desktop 9p share, which is
# too slow for building and running a Wine prefix. Keep the prefix in container
# storage there; it is rebuilt automatically when the container is recreated.
wine_prefix() {
    if on_9p_share; then echo /tmp/amp-coop-wine; else printf '%s\n' "$ROOT/.wine"; fi
}

check_port() {
    if [[ ! "$1" =~ ^[1-9][0-9]{0,4}$ ]] || (( 10#$1 > ${2:-65535} )); then
        die 'Invalid allocated port'
    fi
}

# Accept "latest" or a tag, with or without the leading v.
manifest_url() {
    local version=$1
    if [[ -z "$version" || "${version,,}" == latest ]]; then
        printf '%s\n' "$REPO/releases/latest/download/manifest.json"
        return
    fi
    [[ "$version" =~ ^[0-9] ]] && version="v$version"
    [[ "$version" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die 'Invalid Release version; use latest or a tag such as v0.1.9'
    printf '%s\n' "$REPO/releases/download/$version/manifest.json"
}

need_bsdtar() {
    command -v bsdtar >/dev/null ||
        die 'Missing dependency: bsdtar (package libarchive-tools). Recreate the container so AMP installs it, or install it on the host'
}

need_space() {
    local dir=$1 bytes=$2 free
    free=$(df -PB1 -- "$dir" | awk 'NR == 2 {print $4}')
    if [[ "$free" =~ ^[0-9]+$ ]] && (( free < bytes )); then
        die "Not enough disk space in $dir: $((bytes / 1048576)) MiB needed, $((free / 1048576)) MiB free"
    fi
}

update() {
    local url manifest tag asset bytes sha cache archive part have=0 installed
    local target="$ROOT/server" staging="$ROOT/.server-staging" old="$ROOT/.server-old"
    command -v curl >/dev/null || die 'Missing dependency: curl'
    need_bsdtar
    url=$(manifest_url "${1:-latest}")
    # The release's small manifest.json names the full dedicated server archive,
    # which is hosted outside GitHub, together with its size and checksum.
    manifest=$(curl -fsSL --proto '=https' --retry 3 --connect-timeout 30 --max-time 120 "$url") ||
        die "Cannot download $url; check the Release version setting. Existing files were left in place"
    jq -e '(.tag | type == "string" and test("^[A-Za-z0-9._-]+$")) and
      (.windows.url | type == "string" and test("^https://[^[:space:]]+$")) and
      (.windows.bytes | type == "number" and . > 0 and floor == .) and
      (.windows.sha256 | type == "string" and test("^[0-9a-fA-F]{64}$"))' <<< "$manifest" >/dev/null ||
        die 'Release manifest has no usable dedicated server download; existing files were left in place'
    tag=$(jq -r .tag <<< "$manifest")
    asset=$(jq -r .windows.url <<< "$manifest")
    bytes=$(jq -r .windows.bytes <<< "$manifest")
    sha=$(jq -r '.windows.sha256 | ascii_downcase' <<< "$manifest")

    # Refuse symlinks/unmanaged destinations before deleting anything.
    [[ ! -L "$target" && ! -L "$staging" && ! -L "$old" ]] || die 'Refusing a symlink as server directory'
    if [[ -e "$target" && ! -f "$target/.amp-coop-managed" ]]; then
        die 'server/ is not managed by this template; move it aside before Update'
    fi
    # Finish a swap that was interrupted between its two renames.
    if [[ ! -e "$target" && -f "$old/.amp-coop-ready" ]]; then mv -- "$old" "$target"; fi
    rm -rf -- "$staging" "$old"

    # The ready marker holds the checksum of the installed archive.
    installed=$(cat -- "$target/.amp-coop-ready" 2>/dev/null || true)
    if [[ "$installed" == "$sha" && -f "$target/engine/dotnet/dotnet.exe" ]]; then
        log "$tag is already installed"
        return
    fi

    # On Windows hosts the instance folder is a slow Docker Desktop 9p share, so
    # keep the archive in container storage there.
    if on_9p_share; then cache=/tmp/amp-coop-download; else cache="$ROOT/.download"; fi
    mkdir -p -- "$cache"
    archive="$cache/$sha.7z"
    part="$archive.part"
    # Keep only this release's partial download, so a retried Update resumes it.
    find "$cache" -mindepth 1 -maxdepth 1 -type f ! -name "$sha.7z" ! -name "$sha.7z.part" -delete
    if [[ ! -f "$archive" ]]; then
        if [[ -f "$part" ]]; then have=$(stat -c %s "$part"); fi
        if (( have > bytes )); then rm -f -- "$part"; have=0; fi
        need_space "$cache" $((bytes - have))
        log "Downloading $tag dedicated server ($((bytes / 1048576)) MiB)"
        download "$asset" "$part" "$bytes"
        log 'Verifying checksum'
        if [[ "$(sha256sum < "$part")" != "$sha  -" ]]; then
            rm -f -- "$part"
            die 'Checksum mismatch; the download was discarded and existing files were left in place'
        fi
        mv -f -- "$part" "$archive"
    fi

    # Releases unpack to about 1.5 times the archive size.
    need_space "$ROOT" $((bytes * 2))
    log "Extracting $tag"
    mkdir -- "$staging"
    if ! bsdtar -x -f "$archive" -C "$staging" </dev/null; then
        rm -rf -- "$staging"
        die 'Extraction failed; existing files were left in place'
    fi
    install_staged "$staging" "$target" "$old" "$sha"
    rm -rf -- "$cache"
    log "$tag installed. Players need the same mod version: $REPO/releases/tag/$tag"
}

# Retry dropped connections, resuming where the last attempt stopped.
download() {
    local url=$1 part=$2 bytes=$3 attempt size pid
    for attempt in 1 2 3 4 5; do
        curl -fsSL --proto '=https' --connect-timeout 30 --speed-limit 1024 --speed-time 120 \
            -C - -o "$part" -- "$url" &
        pid=$!
        while kill -0 "$pid" 2>/dev/null; do
            sleep 10 >/dev/null 2>&1 &
            wait -n "$pid" $! 2>/dev/null || true
            size=$(stat -c %s "$part" 2>/dev/null || echo 0)
            log "Downloaded $((size / 1048576)) of $((bytes / 1048576)) MiB"
        done
        wait "$pid" || true
        size=$(stat -c %s "$part" 2>/dev/null || echo 0)
        if (( size == bytes )); then return; fi
        if (( size > bytes )); then rm -f -- "$part"; fi
        log "Download interrupted (attempt $attempt of 5)"
        sleep 5
    done
    die 'Download failed; run Update again to resume it. Existing files were left in place'
}

# Swap in the new application files. Campaign saves and settings are in data/,
# which this never touches.
install_staged() {
    local staging=$1 target=$2 old=$3 sha=$4 game found
    found=$(find "$staging" -maxdepth 5 -type f -path '*/engine/dotnet/dotnet.exe' -print -quit)
    if [[ -z "$found" ]]; then
        rm -rf -- "$staging"
        die 'Archive layout is not recognized; existing files were left in place'
    fi
    game=${found%/engine/dotnet/dotnet.exe}
    touch "$game/.amp-coop-managed"
    printf '%s\n' "$sha" > "$game/.amp-coop-ready"
    if [[ -e "$target" ]]; then mv -- "$target" "$old"; fi
    mv -- "$game" "$target"
    rm -rf -- "$staging" "$old"
}

prepare_config() {
    local port=$1 data="$ROOT/data" temporary old
    check_port "$port"
    settings
    mkdir -p -- "$data"
    old="$data/server-config.json"
    # AMP maps settings directly into this file. Only normalize engine defaults
    # and the allocated port; never replace UI settings from a second file.
    temporary=$(mktemp "$data/.server-config.XXXXXX")
    if ! jq --argjson port "$port" '
      . + {port:$port, saveName:(.saveName // "saveauto1"),
        autosaveMinutes:(.autosaveMinutes // 5), logFile:true, steam:(.steam // false),
        password:(.password // "")}
      ' "$old" > "$temporary"; then
        rm -f -- "$temporary"
        die 'Invalid JSON configuration; existing server-config.json was preserved'
    fi
    chmod 600 "$temporary"
    mv -f -- "$temporary" "$old"
}

prepare() {
    local port=$1 expected=$2 selection=$3 client_code=$4 game="$ROOT/server" data name mid binary wine_version
    check_port "$port"
    for binary in wine wineboot wineserver xvfb-run socat timeout python3; do
        command -v "$binary" >/dev/null || die "Missing container dependency: $binary"
    done
    [[ -f "$game/.amp-coop-managed" && -f "$game/.amp-coop-ready" && -f "$game/engine/dotnet/dotnet.exe" ]] || die 'Complete Update to stage the server before Start'
    prepare_config "$port"
    data="$ROOT/data"
    name=$(jq -r '.saveName // "saveauto1"' "$data/server-config.json")
    mkdir -p -- "$data/Game Saves"
    if [[ ! -f "$data/Game Saves/$name.sav" ]]; then
        cp -- "$game/server-data/Game Saves/default_new_game.sav" "$data/Game Saves/$name.sav"
    fi
    WINEPREFIX=$(wine_prefix)
    # Creating the prefix with mscoree off skips Wine's Mono installer prompt.
    export WINEPREFIX WINEARCH=win64 WINEDEBUG=-all WINEDLLOVERRIDES='mscoree,mshtml='
    wine_version=$(wine --version)
    # The marker is written only after a complete initialization, so a prefix
    # left behind by an interrupted wineboot is rebuilt instead of reused. It
    # names the Wine version, because a newer Wine would update the prefix on Start
    # and show that prompt. The prefix holds no campaign data.
    if [[ "$(cat -- "$WINEPREFIX/.amp-coop-prefix-ok" 2>/dev/null)" != "$wine_version" || ! -f "$WINEPREFIX/system.reg" ]]; then
        [[ ! -L "$WINEPREFIX" ]] || die 'Refusing a symlink as Wine prefix'
        rm -rf -- "$WINEPREFIX"
        # Wine won't create a prefix inside a folder it doesn't own, such as /tmp.
        mkdir -p -m 700 -- "$WINEPREFIX"
        if ! timeout 900 xvfb-run -a wineboot -i; then
            wineserver -k || true
            rm -rf -- "$WINEPREFIX"
            die 'Wine prefix initialization failed'
        fi
        timeout 15 wineserver -k || true
        timeout 15 wineserver -w || true
        [[ -f "$WINEPREFIX/system.reg" ]] || die 'Wine registry missing after initialization'
        printf '%s\n' "$wine_version" > "$WINEPREFIX/.amp-coop-prefix-ok"
    fi
    mid=$(sed -n 's/.*<Id[[:space:]]*value="\([A-Za-z0-9_.-]*\)".*/\1/p' "$game/engine/Modules/Coop/SubModule.xml" | head -n 1)
    [[ "$mid" =~ ^[A-Za-z0-9_.-]+$ ]] || die 'Cannot read Coop module Id'
    [[ "$expected" =~ ^[A-Za-z0-9_.-]+$ && "$mid" == "$expected" ]] || die "Installed module is $mid; template CoopModuleId must match it before Start"
    stage_mods "$mid" "$selection" "$client_code"
    log 'Pre-start preparation complete; AMP will launch the engine directly'
}

# Mods come from three places under mods/: folders and archives the user uploads,
# downloads/ (direct links, fetched on Update) and workshop/ (AMP's Steam Workshop
# store). Loading happens on Start, so an uploaded mod needs no Update.
mod_dirs() {
    mkdir -p -- "$ROOT/mods/downloads" "$ROOT/mods/workshop"
}

unpack_mod() {
    local archive=$1 target=$2
    rm -rf -- "$target.part"
    mkdir -p -- "$target.part"
    # bsdtar can't read every RAR file, such as older solid ones. unar can.
    if ! bsdtar -x -f "$archive" -C "$target.part" </dev/null 2>"$target.log"; then
        rm -rf -- "$target.part"
        mkdir -p -- "$target.part"
        if ! command -v unar >/dev/null ||
            ! unar -quiet -force-overwrite -no-directory -password '' -output-directory "$target.part" "$archive" </dev/null; then
            cat -- "$target.log" >&2
            rm -rf -- "$target.part" "$target.log"
            return 1
        fi
    fi
    rm -f -- "$target.log"
    rm -rf -- "$target"
    mv -- "$target.part" "$target"
}

download_mods() {
    local urls=$1 url staging="$ROOT/mods/.downloads-new" file count=0
    mod_dirs
    rm -rf -- "$staging"
    mkdir -- "$staging"
    set -f
    for url in $urls; do
        set +f
        [[ "$url" =~ ^https://[^[:space:]]+$ ]] || die "Mod download link must start with https://: $url"
        count=$((count + 1))
        file="$staging/$(printf '%03d' "$count").archive"
        log "Downloading mod: $url"
        curl -fsSL --proto '=https' --retry 3 --connect-timeout 30 --speed-limit 1024 --speed-time 120 \
            -o "$file" -- "$url" || { rm -rf -- "$staging"; die "Mod download failed: $url"; }
        unpack_mod "$file" "${file%.archive}" || {
            rm -rf -- "$staging"
            die "Not a zip, 7z or rar file: $url. Use a direct download link, or upload the mod to the mods folder"
        }
        rm -f -- "$file"
        if [[ -z "$(find "${file%.archive}" -iname SubModule.xml -print -quit)" ]]; then
            rm -rf -- "$staging"
            die "No Bannerlord module (SubModule.xml) in $url"
        fi
    done
    set +f
    # Replace the previous downloads only once every link has worked.
    rm -rf -- "$ROOT/mods/downloads"
    mv -- "$staging" "$ROOT/mods/downloads"
    if (( count )); then log "Downloaded $count mod archive(s)"; fi
}

# Unpack uploaded archives into mods/.unpacked, keyed by name, size and date so
# a replaced archive is unpacked again and a deleted one is removed.
unpack_uploads() {
    local archive key cache="$ROOT/mods/.unpacked" entry
    local -A keep=()
    mkdir -p -- "$cache"
    while IFS= read -r -d '' archive; do
        need_bsdtar
        key="$(basename -- "$archive").$(stat -c '%s-%Y' -- "$archive")"
        keep[$key]=1
        [[ ! -d "$cache/$key" ]] || continue
        log "Unpacking $(basename -- "$archive")"
        unpack_mod "$archive" "$cache/$key" ||
            die "Cannot unpack mods/$(basename -- "$archive"); upload it again or delete it"
    done < <(find "$ROOT/mods" -mindepth 1 -maxdepth 1 -type f \( -iname '*.zip' -o -iname '*.7z' -o -iname '*.rar' \) -print0 | sort -z)
    while IFS= read -r -d '' entry; do
        [[ -n "${keep[$(basename -- "$entry")]:-}" ]] || rm -rf -- "$entry"
    done < <(find "$cache" -mindepth 1 -maxdepth 1 -print0)
}

# Put the selected mods into the engine's Modules folder and write the module
# list for start.
stage_mods() {
    local module=$1 selection=$2 client_code=$3 link=1
    mod_dirs
    unpack_uploads
    if on_9p_share; then link=0; fi
    python3 -I - "$ROOT" "$module" "$selection" "$client_code" "$link" <<'PYTHON' || die 'Mods could not be prepared; see the message above'
import os, re, shutil, sys
import xml.etree.ElementTree as ET
from pathlib import Path

root, coop, selection, client_code, link = Path(sys.argv[1]), *sys.argv[2:]
modules = root / 'server/engine/Modules'
MARKER = '.amp-coop-mod'
# Official modules the dedicated server does not ship. Mods often name them as
# dependencies, and they must never be replaced by an upload.
OFFICIAL = {'native', 'sandboxcore', 'sandbox', 'storymode', 'custombattle', 'multiplayer',
            'birthanddeath', 'fastmode', 'navaldlc', 'dedicatedserver.windows', 'coop', 'coopnightly'}


def log(text):
    print('[coop] ' + text, flush=True)


def fail(text):
    sys.exit('[coop] ERROR: ' + text)


def child(folder, name):
    """Find an entry by name, ignoring case as Windows does."""
    if folder and folder.is_dir():
        for entry in folder.iterdir():
            if entry.name.lower() == name.lower():
                return entry
    return None


def value(element, tag):
    found = element.find(tag)
    return (found.get('value') or '').strip() if found is not None else ''


def find_modules(base):
    """Module folders under base, without looking inside a module."""
    found = []
    for path, dirs, files in os.walk(base, followlinks=True):
        if any(name.lower() == 'submodule.xml' for name in files):
            found.append(Path(path))
            dirs.clear()
        elif len(Path(path).relative_to(base).parts) >= 5:
            dirs.clear()
        dirs.sort()
    return found


# Remove what an earlier Start staged. Only folders carrying our marker go.
for entry in modules.iterdir():
    if entry.is_dir() and not entry.is_symlink() and (entry / MARKER).is_file():
        shutil.rmtree(entry)
shipped = {entry.name.lower() for entry in modules.iterdir()} | OFFICIAL

# Uploads win over downloads, which win over the Workshop.
mods_dir = root / 'mods'
uploads = [entry for entry in sorted(mods_dir.iterdir())
           if entry.is_dir() and entry.name not in ('downloads', 'workshop') and not entry.name.startswith('.')]
sources = [(entry, 'mods') for entry in uploads]
sources += [(mods_dir / '.unpacked', 'mods'), (mods_dir / 'downloads', 'download'), (mods_dir / 'workshop', 'Workshop'),
            (root / 'steamapps/workshop/content/261550', 'Workshop')]
available = {}
for base, origin in sources:
    for folder in find_modules(base) if base.is_dir() else []:
        try:
            tree = ET.fromstring(child(folder, 'SubModule.xml').read_bytes().strip())
        except (ET.ParseError, ValueError) as error:
            fail(f'{folder.relative_to(root)}/SubModule.xml is not valid XML: {error}')
        mid = value(tree, 'Id')
        if not re.fullmatch(r'[A-Za-z0-9_.\-]+(?: [A-Za-z0-9_.\-]+)*', mid):
            fail(f'{folder.relative_to(root)} has an unusable module Id: {mid!r}')
        if mid.lower() in shipped:
            log(f'Skipping {mid} from {origin}: it is part of the game or the co-op server')
            continue
        if mid.lower() in available:
            log(f'Skipping a second copy of {mid} from {origin}')
            continue
        needs, after, before = [], [], []
        for dep in tree.iterfind('DependedModules/DependedModule'):
            optional = (dep.get('Optional') or '').lower() == 'true'
            (after if optional else needs).append((dep.get('Id') or '').strip())
        for dep in tree.iterfind('ModulesToLoadAfterThis/Module'):
            before.append((dep.get('Id') or '').strip())
        for dep in tree.iterfind('DependedModuleMetadatas/DependedModuleMetadata'):
            name, order = (dep.get('id') or '').strip(), dep.get('order')
            if order == 'LoadBeforeThis':
                after.append(name)
            elif order == 'LoadAfterThis':
                before.append(name)
        available[mid.lower()] = dict(id=mid, folder=folder, origin=origin, version=value(tree, 'Version'),
                                      needs=needs, after=after, before=before, tree=tree,
                                      code=tree.find('SubModules/SubModule') is not None)

client_code = {name.strip().lower() for name in client_code.split(',') if name.strip()}
for name in sorted(client_code - available.keys()):
    fail(f'Mod {name} is in Run client code on server but is not installed')

wanted = selection.strip().strip(',').strip()
if wanted.lower() == 'all':
    # Alphabetical, moved only as far as the mods' own load-order rules need.
    after = {key: {d.lower() for d in mod['needs'] + mod['after']} & available.keys() for key, mod in available.items()}
    for key, mod in available.items():
        for other in mod['before']:
            if other.lower() in after:
                after[other.lower()].add(key)
    order, left = [], sorted(available)
    while left:
        key = next((k for k in left if not after[k] & (set(left) - {k})), None)
        if key is None:
            fail('These mods each need to load after another: ' + ', '.join(available[k]['id'] for k in left) +
                 '. Set the order yourself in Mods to load')
        order.append(key)
        left.remove(key)
elif wanted.lower() in ('', 'none'):
    order = []
else:
    order = []
    for name in (part.strip() for part in wanted.split(',')):
        if name and name.lower() not in order:
            if name.lower() not in available:
                fail(f'Mod {name} is in Mods to load but is not installed. Installed: ' +
                     (', '.join(mod['id'] for mod in available.values()) or 'none'))
            order.append(name.lower())

for position, key in enumerate(order):
    mod = available[key]
    for dep in mod['needs']:
        if dep and dep.lower() not in shipped and dep.lower() not in order[:position]:
            where = 'loads later; change the order in Mods to load' if dep.lower() in order else 'is not loaded'
            fail(f"{mod['id']} needs {dep}, which {where}")
    target = modules / mod['id']
    target.mkdir()
    (target / MARKER).touch()

    def place(source, destination):
        if link == '1':
            destination.symlink_to(source.resolve(), target_is_directory=source.is_dir())
        elif source.is_dir():
            shutil.copytree(source, destination)
        else:
            shutil.copy2(source, destination)

    bin_dir = child(mod['folder'], 'bin')
    for entry in mod['folder'].iterdir():
        if entry != bin_dir and entry.name != MARKER and entry.name.lower() != 'submodule.xml':
            place(entry, target / entry.name)
    server_bin = child(bin_dir, 'Win64_Shipping_Server')
    client_bin = child(bin_dir, 'Win64_Shipping_Client')
    asked = key in client_code
    blocked = None
    if child(server_bin, '0Harmony.dll'):
        blocked, server_bin = server_bin, None
    elif asked and not server_bin and child(client_bin, '0Harmony.dll'):
        blocked = client_bin
    note = ''
    if bin_dir and bin_dir.is_dir():
        (target / 'bin').mkdir()
        for entry in bin_dir.iterdir():
            if entry != blocked or entry == client_bin:
                place(entry, target / 'bin' / entry.name)
        if asked and not server_bin and client_bin and not blocked:
            place(client_bin, target / 'bin/Win64_Shipping_Server')
            note = ' (running its client code)'
    if blocked:
        note = ' (code runs for players only: it includes Harmony, which would crash the co-op server)'
    elif mod['code'] and not server_bin and not note:
        note = ' (code runs for players only)'
    if mod['code'] and not server_bin and 'client code' not in note:
        # Without its DLL entries the engine doesn't log load errors for code that
        # isn't there. Co-op compares only the Id and version with the players'.
        for entry in mod['tree'].findall('SubModules'):
            entry.clear()
    (target / 'SubModule.xml').write_bytes(ET.tostring(mod['tree'], encoding='utf-8', xml_declaration=True))
    log(f"Mod {position + 1}: {mod['id']} {mod['version']} from {mod['origin']}{note}")

idle = [mod['id'] for key, mod in available.items() if key not in order]
if idle:
    log('Installed but not loaded: ' + ', '.join(idle))
if order:
    log('Players need the same mods and versions, or the server refuses them')
names = ['Native', 'SandBoxCore', 'Sandbox', coop] + [available[key]['id'] for key in order] + ['DedicatedServer.Windows']
(root / 'server/.amp-coop-modules').write_text('_MODULES_*' + '*'.join(names) + '*_MODULES_\n')
PYTHON
}

# Preserve every original console line. The additional AMP-Coop lines translate
# full @DS@ rosters into the individual events GenericModule understands.
track_players() {
    jq --unbuffered -Rnr '
      def clean_field: gsub("[\u0000-\u001f\u007f]"; " ");
      def valid_roster:
        try (type == "object" and .ev == "players" and (.list | type == "array") and
          all(.list[]; type == "object" and (.id | type == "number") and
            .id >= 0 and .id <= 2147483647 and .id == (.id | floor) and (.name | type == "string") and
            ((.addr // "") | type == "string")) and
          ([.list[].id] | unique | length) == (.list | length)) catch false;
      def changed($a; $b): $a == null or $b == null or $a.name != $b.name or $a.addr != $b.addr;
      def apply_roster($next):
        .players as $old |
        .out += [ $old | to_entries[] | select(changed(.value; $next[.key])) |
          "[AMP-Coop] leave\tpeer-" + .key ] |
        .out += [ $next | to_entries[] | select(changed($old[.key]; .value)) |
          "[AMP-Coop] join\tpeer-" + .key + "\t" + .value.name + "\t" + .value.addr ] |
        .players = $next;
      def snapshot($event):
        .players as $old |
        ($event.list | map(.id | tostring)) as $present |
        (reduce $event.list[] as $p ({};
          ($p.id | tostring) as $id |
          ($p.name | clean_field) as $raw |
          (if $raw != "" and $raw != "(joining)" then $raw
           else $old[$id].rawName // null end) as $name |
          if $name == null then . else
            (if $old[$id].rawName == $name then $old[$id].name else $name end) as $preferred |
            ([.[] | .name] + [$old | to_entries[] |
              select(.key != $id and (.key as $k | $present | index($k)) != null) | .value.name]) as $used |
            (if ($used | index($preferred)) == null then $preferred else
              ($name + " [peer " + $id + "]") |
              until(. as $candidate | ($used | index($candidate)) == null; . + "#") end) as $display |
            .[$id] = {rawName:$name, name:$display, addr:(($p.addr // "") | clean_field)}
          end)) as $next |
        apply_roster($next);
      foreach (inputs, null) as $line (
        {players:{}, buffer:null, out:[]};
        .out = (if $line == null then [] else [$line] end) |
        if $line == null then apply_roster({}) else
          ($line | gsub("\u001b\\[[0-?]*[ -/]*[@-~]"; "") | sub("\r+$"; "")) as $clean |
          ((try ($clean | capture("^\\[DedicatedServer\\] player disconnected: peer (?<id>[0-9]+)(?:\\s|\\(|$)")) catch null) // null) as $disconnect |
          if $disconnect != null then
            .buffer = null | apply_roster(.players | del(.[$disconnect.id]))
          else
            if ($clean | test("^\\s*@DS@")) then
              .buffer = ($clean | sub("^\\s*@DS@"; ""))
            elif .buffer != null then .buffer += $clean
            else . end |
            if .buffer != null then
              if (.buffer | length) > 1048576 then .buffer = null else
                (try {value:(.buffer | fromjson)} catch null) as $parsed |
                if $parsed != null then
                  .buffer = null |
                  if ($parsed.value | valid_roster) then snapshot($parsed.value) else . end
                else . end
              end
            else . end
          end
        end;
        .out[])
    '
}

# Runs inside socat, which would split the module list at the spaces some module
# Ids contain.
run_engine() {
    exec wine ../../dotnet/dotnet.exe TaleWorlds.Starter.DotNetCore.dll "$COOP_MODULE_LIST"
}

start() {
    local module=$1
    [[ "$module" =~ ^[A-Za-z0-9_.-]+$ ]] || die 'Invalid Coop module Id'
    cd -- "$ROOT/server/engine/bin/Win64_Shipping_Server"
    WINEPREFIX=$(wine_prefix)
    [[ -f "$WINEPREFIX/.amp-coop-prefix-ok" ]] || die 'Wine prefix missing; Start again to rebuild it'
    COOP_MODULE_LIST=$(cat -- "$ROOT/server/.amp-coop-modules" 2>/dev/null) || die 'Module list missing; Start again to rebuild it'
    [[ "$COOP_MODULE_LIST" == "_MODULES_*Native*SandBoxCore*Sandbox*$module*"*"DedicatedServer.Windows*_MODULES_" ]] || die 'Module list is damaged; Start again to rebuild it'
    export COOP_MODULE_LIST
    # mscoree must stay enabled: Wine 11 can't load the server's .NET libraries
    # without it.
    env "WINEPREFIX=$WINEPREFIX" "WINEDLLOVERRIDES=mshtml=" "BANNERLORD_USER_DIR=Z:$ROOT/data" "COOP_DATA_DIR=Z:$ROOT/data" \
      "DOTNET_ROOT=Z:$ROOT/server/engine/dotnet" \
      xvfb-run -a socat STDIO "EXEC:/bin/bash ../../../../$SCRIPT engine,pty,setsid,ctty,echo=0,inlcr" \
      | track_players
}

main() {
    command -v jq >/dev/null || die 'jq is required; refresh the AMP container packages'
    case "${1:-}" in
        update) update "${2:-latest}"; download_mods "${3:-}" ;;
        init) settings; mod_dirs ;;
        prepare) [[ $# == 5 ]] || die 'Usage: mount-and-blade2-coop-github.sh prepare GAME_PORT MODULE_ID MODS CLIENT_CODE'; prepare "$2" "$3" "$4" "$5" ;;
        start) [[ $# == 2 ]] || die 'Usage: mount-and-blade2-coop-github.sh start MODULE_ID'; start "$2" ;;
        engine) run_engine ;;  # internal, used by start
        *) die 'Usage: mount-and-blade2-coop-github.sh init|update [VERSION [MOD_URLS]]|prepare GAME_PORT MODULE_ID MODS CLIENT_CODE|start MODULE_ID' ;;
    esac
}
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then main "$@"; fi
