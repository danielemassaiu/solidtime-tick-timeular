# Sourced by build.sh and test.sh. Sets SWIFT_FLAGS.
#
# With full Xcode nothing special is needed. A Command Line Tools install that was
# upgraded in place can carry stale files that break compiling (duplicate
# SwiftBridging module map, outdated PackageDescription private interfaces).
# Those are worked around here with a file overlay; nothing system-wide changes.
SWIFT_FLAGS=()
CLT=/Library/Developer/CommandLineTools

if [[ "$(xcode-select -p)" == "$CLT" ]]; then
    WORK="$ROOT/.toolchain"
    mkdir -p "$WORK"

    # Swift Testing ships outside the default search path in the Command Line Tools.
    DEV="$CLT/Library/Developer"
    SWIFT_FLAGS+=(-Xswiftc -F -Xswiftc "$DEV/Frameworks"
                  -Xlinker -rpath -Xlinker "$DEV/Frameworks"
                  -Xlinker -rpath -Xlinker "$DEV/usr/lib")

    roots=()
    if [[ -f "$CLT/usr/include/swift/module.modulemap" && -f "$CLT/usr/include/swift/bridging.modulemap" ]]; then
        : > "$WORK/empty.modulemap"
        roots+=("{\"type\":\"file\",\"name\":\"$CLT/usr/include/swift/module.modulemap\",\"external-contents\":\"$WORK/empty.modulemap\"}")
        printf '{"version":0,"case-sensitive":"false","roots":[%s]}\n' "$(IFS=,; echo "${roots[*]}")" > "$WORK/overlay.yaml"
        SWIFT_FLAGS+=(-Xbuild-tools-swiftc -vfsoverlay -Xbuild-tools-swiftc "$WORK/overlay.yaml"
                      -Xswiftc -vfsoverlay -Xswiftc "$WORK/overlay.yaml"
                      -Xcc -ivfsoverlay -Xcc "$WORK/overlay.yaml")
    fi

    if ls "$CLT"/usr/lib/swift/pm/ManifestAPI/PackageDescription.swiftmodule/*.private.swiftinterface >/dev/null 2>&1 \
        && ! swift package --package-path "$ROOT" describe >/dev/null 2>&1; then
        rm -rf "$WORK/pm"
        mkdir -p "$WORK/pm"
        cp -R "$CLT/usr/lib/swift/pm/ManifestAPI" "$CLT/usr/lib/swift/pm/PluginAPI" "$WORK/pm/"
        find "$WORK/pm" -name '*.private.swiftinterface' -delete
        export SWIFTPM_CUSTOM_LIBS_DIR="$WORK/pm"
    fi
fi
