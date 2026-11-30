#!/usr/bin/env bash
# Generates the Skip Fuse project for the app (Xcode and Gradle projects
# included) with `skip init`, then puts this directory's sources into it and
# adds FlareMailKit as a dependency. Needs macOS with Skip installed.
#
#   Apps/FlareMail/Scripts/generate.sh [output directory, default Apps/flaremail-app]
set -euo pipefail

app_dir="$(cd "$(dirname "$0")/.." && pwd)"
apps_dir="$(dirname "$app_dir")"
out="${1:-$apps_dir/flaremail-app}"
parent="$(dirname "$out")"
name="$(basename "$out")"

rm -rf "$out"
mkdir -p "$parent"
(cd "$parent" && skip init --native-app --appid=dev.flaremail.FlareMail "$name" FlareMail)

module="$out/Sources/FlareMail"
echo "== generated template files"
find "$out" -path "$out/.build" -prune -o -type f -print | sed "s|$out/||" | sort
for file in "$out/Package.swift" "$module"/*.swift "$module/Skip/skip.yml"; do
    echo "== $file"
    cat "$file"
done

# The app's own sources. The template's ContentView is replaced by one that
# shows RootView, keeping the name the template's entry point uses.
cp "$app_dir"/Sources/FlareMail/*.swift "$module/"
cp "$app_dir/Sources/FlareMail/Skip/skip.yml" "$module/Skip/skip.yml"
cat > "$module/ContentView.swift" <<'EOF'
import SkipFuseUI

public struct ContentView: View {
    public init() {}

    public var body: some View {
        RootView()
    }
}
EOF

# FlareMailKit, relative to the generated package.
kit="$(python3 -c 'import os, sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$apps_dir/../Clients/FlareMailKit" "$out")"
python3 - "$out/Package.swift" "$kit" <<'EOF'
import re, sys

path, kit = sys.argv[1], sys.argv[2]
source = open(path).read()

# The package-level dependencies list is the first `dependencies: [` after `products:`.
products = source.index("products:")
start = source.index("dependencies: [", products) + len("dependencies: [")
source = source[:start] + f'\n        .package(path: "{kit}"),' + source[start:]

# The FlareMail target's own dependencies.
target = re.search(r'\.target\(\s*name:\s*"FlareMail"\s*,\s*dependencies:\s*\[', source)
if not target:
    sys.exit("could not find the FlareMail target's dependencies in Package.swift")
source = source[:target.end()] + '\n            .product(name: "FlareMailKit", package: "FlareMailKit"),' + source[target.end():]

open(path, "w").write(source)
EOF

echo "== patched Package.swift"
cat "$out/Package.swift"
