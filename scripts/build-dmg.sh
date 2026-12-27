#!/bin/zsh
# упаковывает zip выпуска в DMG с ярлыком Applications и инструкцией, затем проверяет содержимое образа
set -euo pipefail

(( $# == 1 )) || { print -u2 'Использование: scripts/build-dmg.sh dist/Kampsis-vВЕРСИЯ-macos-arm64.zip'; exit 2 }
root=${0:A:h:h}
archive=${1:A}
[[ -f $archive && ${archive:t} == Kampsis-v*-macos-arm64.zip ]] || {
  print -u2 "нужен zip из scripts/build.sh selfsigned, получено $archive"
  exit 2
}
image=${archive:r}.dmg
[[ ! -e $image && ! -e $image.sha256 ]] || { print -u2 "образ уже существует: $image"; exit 2 }
command -v uv >/dev/null || { print -u2 'для сборки DMG нужен uv: brew install uv'; exit 2 }

stage=$(mktemp -d ${TMPDIR:-/tmp}/KampsisDMG.XXXXXX)
mountpoint=$stage/mounted
mounted=0
detach_image() {
  if (( mounted )); then
    hdiutil detach -quiet "$mountpoint" || { print -u2 "Не удалось отключить образ: $mountpoint"; return 1; }
    mounted=0
  fi
}
trap 'detach_image' EXIT

ditto -x -k $archive $stage/source
app=$stage/source/Kampsis.app
version=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' $app/Contents/Info.plist)
[[ ${archive:t} == Kampsis-v$version-macos-arm64.zip ]] || {
  print -u2 "версия в имени архива не совпадает с приложением ($version)"
  exit 2
}
$root/scripts/verify-release-signature.sh $app

UV_CACHE_DIR=$root/.build/uv-cache UV_TOOL_DIR=$root/.build/uv-tools \
  uv tool run --from dmgbuild==1.6.7 dmgbuild \
  -s $root/installer/dmg/settings.py -D app=$app -D assets=$root/installer/dmg \
  "Kampsis $version" $stage/Kampsis.dmg
hdiutil verify -quiet $stage/Kampsis.dmg

mkdir $mountpoint
hdiutil attach -readonly -nobrowse -quiet -mountpoint $mountpoint $stage/Kampsis.dmg
mounted=1
$root/scripts/verify-release-signature.sh $mountpoint/Kampsis.app
changes=$(/usr/bin/rsync -rlcn --delete --itemize-changes $app/ $mountpoint/Kampsis.app/)
[[ -z $changes ]] || { print -u2 "приложение в образе отличается от архива: $changes"; exit 2 }
[[ -L $mountpoint/Applications && $(readlink $mountpoint/Applications) == /Applications ]] || {
  print -u2 'в образе нет ярлыка Applications'
  exit 2
}
cmp $root/installer/dmg/guide.html $mountpoint/Install.html
[[ -f $mountpoint/.DS_Store ]] || { print -u2 'в образе нет раскладки окна Finder'; exit 2 }
detach_image

mv $stage/Kampsis.dmg $image
(cd ${image:h} && shasum -a 256 ${image:t} > ${image:t}.sha256)
print "Образ собран и проверен: $image"
