#!/usr/bin/env bash
# Builds the servers named, or every one, at its pinned version, with the bench and the worlds
# they read. Steps already done are skipped. `bench` builds only the bench, and the targets named
# after a terrain only that world for one server family, which CI makes once in jobs of their own
# and shares with the rest.
# Usage: ./setup.sh [vanilla|lightning-rod|pumpkin|steel|soulshale|paper|folia|fabric-optimized|bench
#                   |terrain-<terrain>|import-<terrain>|steel-<terrain>|tile]..., with terrains real, flat, wide and tiled,
#                   though Lightning Rod imports its tiled world only with `tile`
set -euo pipefail
cd "$(dirname "$0")"
# The flake's lock pins every toolchain, so local builds happen inside its shell. CI installs the
# same versions itself, which is faster than Nix there, and sets MC_SERVER_BENCH_SHELL.
if [ -z "${MC_SERVER_BENCH_SHELL:-}" ]; then exec nix develop --command "$0" "$@"; fi
root=$PWD
build=$root/servers/build
mkdir -p "$build/versions"
targets=" ${*:-bench vanilla lightning-rod pumpkin steel soulshale paper folia fabric-optimized terrain-real terrain-flat terrain-wide terrain-tiled import-real import-flat import-wide steel-real steel-flat steel-wide steel-tiled tile} "
wants() {
  for name in "$@"; do [[ $targets == *" $name "* ]] && return 0; done
  return 1
}
# The commit a server was built from, which its results name.
record() {
  git -C "servers/$1" rev-parse --short=12 HEAD > "$build/versions/$1"
}

# Every server built from source targets the same CPU model: this machine's unless told one, as
# CI does, which builds on one machine and runs on others, with any features past the model's
# after it, like x86_64_v3+aes. Zig takes them together and names the model with underscores;
# Rust takes features apart and names the model with dashes.
model=${MC_SERVER_BENCH_CPU:-native}
cpu=-Dcpu=$model
base=${model%%+*}
rust_flags=("-Ctarget-cpu=${base//_/-}")
features=${model#"$base"}
if [ -n "$features" ]; then
  features=${features#+}
  rust_flags+=("-Ctarget-feature=+${features//+/,+}")
fi
scenarios/cpu.sh

# The bench builds against Lightning Rod's protocol packages, and so does its Lightning Rod server.
if wants bench lightning-rod; then git submodule update --init servers/lightning-rod; fi
if wants bench; then zig build -Drelease "$cpu"; fi

# Vanilla 26.3, checked against the hash Mojang publishes. It also generates the worlds. Every
# server in the bench runs this release.
minecraft=26.3
jar=servers/vanilla/server.jar
sha=33680f5f2ac32864d6d7cf5e56a705fdb3e05f4c
vanilla_jar() {
  if ! echo "$sha  $jar" | sha1sum --check --status 2>/dev/null; then
    mkdir -p servers/vanilla
    curl -fsSL -o "$jar" "https://piston-data.mojang.com/v1/objects/$sha/server.jar"
    echo "$sha  $jar" | sha1sum --check
  fi
}
if wants vanilla terrain-real terrain-flat terrain-wide terrain-tiled paper folia fabric-optimized; then
  vanilla_jar
  # Its launcher unpacks libraries on first start, here once rather than in a measured startup.
  if [ ! -d "servers/vanilla/bundle/versions/$minecraft" ]; then
    scratch=$(mktemp -d)
    (cd "$scratch" && java -DbundlerRepoDir="$root/servers/vanilla/bundle" -jar "$root/$jar" --help > /dev/null)
    rm -rf "$scratch"
  fi
  # Paper's launchers patch this same jar, which they would otherwise download each.
  for server in paper folia; do
    if wants "$server"; then
      mkdir -p "servers/$server/cache"
      cp --reflink=auto "$jar" "servers/$server/cache/mojang_$minecraft.jar"
    fi
  done
fi

# The worlds runs start from, pregenerated once so no run generates terrain: real terrain from the
# seed and flat terrain, each a square of radius 64 chunks, and wide flat terrain far enough out
# for the views of 1024 players spread apart. Vanilla generates them for every server reading
# vanilla worlds, Lightning Rod imports them, and SteelMC generates the same chunks itself, below.
# Each world is a target of its own for each that makes it, so CI makes every one in a job of its
# own and runs on a world wait only for that world: `terrain-real`, `terrain-flat` and
# `terrain-wide` make vanilla's.
pregenerate() {
  [ -d "$build/worlds/$2/$1/${3:-world}" ] && return
  [ -x zig-out/bin/bench ] || zig build -Drelease "$cpu"
  ./zig-out/bin/bench pregen --server="$1" --terrain="$2"
}
for terrain in real flat wide tiled; do
  if wants "terrain-$terrain"; then pregenerate vanilla "$terrain"; fi
done

# Lightning Rod, built from its packages by the bench as a server outside its repository would be,
# with the tool that imports vanilla worlds into it.
if wants lightning-rod; then
  zig build -Drelease "$cpu" lightning-rod -p "$build/lightning-rod"
  record lightning-rod
  (cd servers/lightning-rod/tools/world-import && zig build -Doptimize=ReleaseSafe "$cpu" -p "$build/world-import")
fi

# Lightning Rod's worlds: vanilla's imported with their caches built, as vanilla saves its light
# with the chunks, again whenever its commit changes, as another commit may read the caches of an
# earlier import as outdated and start cold. `import-real`, `import-flat` and `import-wide` import
# each world.
import_world() {
  pregenerate vanilla "$1"
  local output=$build/worlds/$1/lightning-rod
  [ -d "$output" ] && cmp -s "$output.version" "$build/versions/lightning-rod" && return
  # An import that crashed leaves its unfinished directory, which the importer will not replace.
  rm -rf "$output" "$output.importing"
  "$build/world-import/bin/world-import" --input "$build/worlds/$1/vanilla/world" --output "$output" --skip-unsupported
  cp "$build/versions/lightning-rod" "$output.version"
}
for terrain in real flat wide; do
  if wants "import-$terrain"; then import_world "$terrain"; fi
done

# Pumpkin, as its README builds it. Its generated data crate needs a deep stack to compile. It
# names only the latest stable Rust, so where rustup manages Rust it builds with 1.99.1, the stable
# release when its pinned release was made, rather than whichever is latest on the day. Its build
# extracts vanilla's data pack from the server jar, the one checked above where it is at hand
# rather than another download.
if wants pumpkin; then
  git submodule update --init --recursive servers/pumpkin
  # Its items keep their age unsigned and their pickup delay in a byte, so an item summoned with a
  # negative age, as lasting longer, is gone the next tick, and one never to be picked up merges.
  # It reads the sky light vanilla leaves out above a chunk's topmost lit section as dark, where
  # vanilla reads full sky, and lights it again from dark around each block placed there.
  for patch in "$root/patches/pumpkin-item-age.patch" "$root/patches/pumpkin-sky-light.patch"; do
    git -C servers/pumpkin apply --reverse --check "$patch" 2>/dev/null || git -C servers/pumpkin apply "$patch"
  done
  rust=1.99.1
  if command -v rustup > /dev/null; then rustup toolchain install --profile minimal "$rust"; fi
  if echo "$sha  $jar" | sha1sum --check --status 2>/dev/null; then export PUMPKIN_MINECRAFT_SERVER_JAR=$root/$jar; fi
  (cd servers/pumpkin && RUSTUP_TOOLCHAIN=$rust RUST_MIN_STACK=1073741824 RUSTFLAGS="${rust_flags[*]}" cargo build --release)
  record pumpkin
fi

# SteelMC, with the nightly toolchain it pins: from rustup where rustup manages Rust, otherwise
# from its own dev shell, with a Rust overlay new enough to have that nightly, which the one its
# lock pins is not. It links with lld. Its build downloads vanilla assets, which the
# sandbox of its Nix package cannot.
if wants steel; then
  git submodule update --init --recursive servers/steel
  # Its console drops piped commands while its queue is full, which the bench's bursts of
  # summons fill. It has no forceload, which generating the same real terrain as vanilla's takes.
  for patch in "$root/patches/steel-console-stdin.patch" "$root/patches/steel-forceload.patch"; do
    git -C servers/steel apply --reverse --check "$patch" 2>/dev/null || git -C servers/steel apply "$patch"
  done
  # Its build reads vanilla's data pack and language out of the server jar, which it downloads
  # unless they are in place, so they come from the jar checked above where it is at hand.
  assets=$root/servers/steel/steel-utils/build_assets
  if [ "$(cat "$assets/builtin_datapacks/minecraft/.version" 2>/dev/null)" != "$minecraft" ] && echo "$sha  $jar" | sha1sum --check --status 2>/dev/null; then
    scratch=$(mktemp -d)
    inner=META-INF/versions/$minecraft/server-$minecraft.jar
    (cd "$scratch" && jar xf "$root/$jar" "$inner" && jar xf "$inner" data/minecraft assets/minecraft/lang/en_us.json assets/minecraft/lang/deprecated.json version.json)
    rm -rf "$assets/builtin_datapacks/minecraft"
    mkdir -p "$assets/builtin_datapacks"
    mv "$scratch/data/minecraft" "$assets/builtin_datapacks/minecraft"
    mv "$scratch/assets/minecraft/lang/en_us.json" "$scratch/assets/minecraft/lang/deprecated.json" "$scratch/version.json" "$assets/"
    echo "$minecraft" > "$assets/builtin_datapacks/minecraft/.version"
    rm -rf "$scratch"
  fi
  # The CPU model joins the target flags its own config sets, which RUSTFLAGS would replace.
  quoted=$(printf '"%s", ' "${rust_flags[@]}")
  flags="target.x86_64-unknown-linux-gnu.rustflags=[${quoted%, }]"
  if command -v rustup > /dev/null; then
    (cd servers/steel && rustup toolchain install && cargo build --release -p steel --config "$flags")
  else
    (cd servers/steel && nix develop "path:$PWD" --no-write-lock-file --override-input rust-overlay github:oxalica/rust-overlay/eb3ba250edb172dd250eb0665c8e46b39f6a7e8d --command cargo build --release -p steel --config "$flags")
  fi
  record steel
fi

# Soulshale 0.1.0-beta.25 for 26.3, its release archive for Linux on x86-64, checked against the
# hash its SHA256SUMS publishes. The archive holds a build for every x86-64 CPU, which starts the
# x86-64-v3 build beside it on CPUs that have AVX2, as the others are built for the machine.
if wants soulshale; then
  archive=servers/soulshale/soulshale-0.1.0-beta.25-mc26.3-linux-x86_64.tar.xz
  archive_sha=a258fad6a639cf92cec52ee30635b506b9f8267c7c9b09abf6881c63d74181bb
  if ! echo "$archive_sha  $archive" | sha256sum --check --status 2>/dev/null; then
    mkdir -p servers/soulshale
    curl -fsSL -o "$archive" "https://github.com/hthoene/soulshale/releases/download/v0.1.0-beta.25%2Bmc26.3/${archive##*/}"
    echo "$archive_sha  $archive" | sha256sum --check
  fi
  [ -x servers/soulshale/soulshale-0.1.0-beta.25-mc26.3-linux-x86_64/soulshale ] || tar -C servers/soulshale -xf "$archive"
  # Its first start fetches vanilla's data pack and language from Mojang's server jar into the
  # server's cache folder, and every run starts in a fresh folder, so the data comes from the jar
  # checked above, once, laid out as it lays it out, and each run links it.
  data=servers/soulshale/vanilla/$sha
  if [ ! -e "$data/.complete" ]; then
    vanilla_jar
    scratch=$(mktemp -d)
    inner=META-INF/versions/$minecraft/server-$minecraft.jar
    (cd "$scratch" && unzip -q "$root/$jar" "$inner" && unzip -q "$inner" data/.mcassetsroot 'data/minecraft/*' assets/minecraft/lang/en_us.json)
    rm -rf "$data"
    mkdir -p "$data"
    mv "$scratch/data" "$scratch/assets" "$data/"
    touch "$data/.complete"
    rm -rf "$scratch"
  fi
fi

# SteelMC's worlds: the same squares of chunks that vanilla pregenerates for every other server,
# generated by SteelMC into its own format, again whenever its build changes. `steel-real`,
# `steel-flat` and `steel-wide` make each world.
steel_world() {
  local output=$build/worlds/$1/steel
  [ -d "$output" ] && cmp -s "$output.version" "$build/versions/steel" && return
  rm -rf "$output"
  pregenerate steel "$1" saves
  cp "$build/versions/steel" "$output.version"
}
for terrain in real flat wide tiled; do
  if wants "steel-$terrain"; then steel_world "$terrain"; fi
done

# The tiled worlds runs read: vanilla's and SteelMC's tiles copied out into their grids in place,
# and Lightning Rod's imported from vanilla's grid. CI keeps only the tiles, which are small, and
# `tile` makes the grids in the job that runs on them.
if wants tile; then
  [ -x zig-out/bin/bench ] || zig build -Drelease "$cpu"
  pregenerate vanilla tiled
  steel_world tiled
  # A grid copied out from a new tile takes a new import.
  if [ ! -e "$build/worlds/tiled/vanilla/tiled" ]; then rm -rf "$build/worlds/tiled/lightning-rod"; fi
  ./zig-out/bin/bench tile --server=vanilla
  ./zig-out/bin/bench tile --server=steel
  import_world tiled
fi

# Downloads a list of `file url sha512` lines into a directory, each checked against the hash
# Modrinth publishes. A jar the list no longer names, an earlier release's, is removed, as the
# loader would load it beside the new one.
fetch_mods() {
  mkdir -p "$1"
  local kept=" "
  while read -r file url sha; do
    if ! echo "$sha  $1/$file" | sha512sum --check --status 2>/dev/null; then
      curl -fsSL -o "$1/$file" "$url"
      echo "$sha  $1/$file" | sha512sum --check
    fi
    kept+="$file "
  done
  for jar in "$1"/*.jar; do
    [[ $kept == *" ${jar##*/} "* ]] || rm "$jar"
  done
}

# Paper and Folia, Paper's fork that ticks regions of the world on threads of their own, from
# PaperMC's download service, checked against the hash it publishes. Their launchers patch the
# vanilla jar and fetch libraries once here, and every run links them.
paper_family() {
  local jar=servers/$1/$1.jar
  if ! echo "$3  $jar" | sha256sum --check --status 2>/dev/null; then
    mkdir -p "servers/$1"
    curl -fsSL -o "$jar" "https://fill-data.papermc.io/v1/objects/$3/$1-$minecraft-$2.jar"
    echo "$3  $jar" | sha256sum --check
  fi
  [ -d "servers/$1/versions/$minecraft" ] || (cd "servers/$1" && java -Dpaperclip.patchonly=true -jar "$1.jar")
}
# Paper 26.3 build 277.
if wants paper; then
  paper_family paper 277 7b1ede07ecd07adea3b6fa1f6438a4e05c9ad7884306f9f91529e702be66c425
fi
# Folia 26.3 build 31, its newest for 26.3.
if wants folia; then
  paper_family folia 31 c6c4db65d72cad13f3c6b3ebb994298c787db4b71e849ce44153876b349a086e
fi

# Fabric Loader 0.20.1 from its installer, checked against the hash Fabric's Maven publishes, and
# the mods pinned to their Modrinth releases for 26.3. The launcher it installs names the release,
# which the file beside it records, so another release installs it again.
if wants fabric-optimized; then
  mkdir -p servers/fabric
  installer=servers/fabric/fabric-installer-1.1.2.jar
  if ! echo "74685b5a0178c4dabd4be741a276d35c59b5ec96  $installer" | sha1sum --check --status 2>/dev/null; then
    curl -fsSL -o "$installer" https://maven.fabricmc.net/net/fabricmc/fabric-installer/1.1.2/fabric-installer-1.1.2.jar
    echo "74685b5a0178c4dabd4be741a276d35c59b5ec96  $installer" | sha1sum --check
  fi
  if [ ! -f servers/fabric/fabric-server-launch.jar ] || [ "$(cat servers/fabric/minecraft-version 2>/dev/null)" != "$minecraft" ]; then
    java -jar "$installer" server -mcversion "$minecraft" -loader 0.20.1 -dir servers/fabric
    echo "$minecraft" > servers/fabric/minecraft-version
  fi
  fetch_mods servers/fabric/mods <<'MODS'
ferritecore-9.0.0-fabric.jar https://cdn.modrinth.com/data/uXXizFIs/versions/d5ddUdiB/ferritecore-9.0.0-fabric.jar d81fa97e11784c19d42f89c2f433831d007603dd7193cee45fa177e4a6a9c52b384b198586e04a0f7f63cd996fed713322578bde9a8db57e1188854ae5cbe584
lithium-fabric-0.26.6+mc26.3.jar https://cdn.modrinth.com/data/gvQqBUqZ/versions/W9og9eYF/lithium-fabric-0.26.6%2Bmc26.3.jar 4c607a6088867b424d3b1ada329dc073090c617f85ca4eb8311bf415e57a499d4c0b02d6fbe3a54cadbe57b36cca6e16871371982dc4316bf37075fa95558403
ScalableLux-fabric-mc26.3-0.3.0-alpha.0.7-all.jar https://cdn.modrinth.com/data/Ps1zyz6x/versions/Rk0njkTn/ScalableLux-fabric-mc26.3-0.3.0-alpha.0.7-all.jar 22a176c9ef8b939b5692fb820e7b2f051fe8d35be3799aa27f352ffb24e3320db1463bcf5dce970d0e8a0d3cf09b7cf200b78476fb81556cb6c35f157bc616af
krypton-0.3.2.jar https://cdn.modrinth.com/data/fQEb0iXm/versions/UugdIYJw/krypton-0.3.2.jar d1d57ebd41395b75b01f130cd9503eb8d208212424a399ff9f367f50be8fbc1c6472442b33c686e777c3148f6a609520e8fb732c755157c358cb207fd4d1123a
MODS
fi
