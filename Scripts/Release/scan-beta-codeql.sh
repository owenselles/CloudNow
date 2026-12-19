#!/bin/bash
set -euo pipefail

version=2.27.7
checksum=677e4202b73c68033e41a082757ece04de17be016910847b2e36a34725ab53b8
workspace="$(pwd -P)"
temporary="${RUNNER_TEMP:?}"
reports="$temporary/codeql-reports"
databases="$temporary/codeql-databases"
mkdir -p "$reports" "$databases"
git rev-parse HEAD > "$reports/commit.txt"

codeql="${RUNNER_TOOL_CACHE:?}/CodeQL/$version/x64/codeql/codeql"
if [[ ! -x "$codeql" ]]; then
  tools="$temporary/codeql-tools"
  bundle="$tools/codeql-bundle-osx64.tar.zst"
  mkdir -p "$tools"
  curl --fail --show-error --silent --location --retry 3 \
    "https://github.com/github/codeql-action/releases/download/codeql-bundle-v$version/codeql-bundle-osx64.tar.zst" \
    --output "$bundle"
  printf '%s  %s\n' "$checksum" "$bundle" | shasum -a 256 --check
  zstd -d --stdout "$bundle" | tar -xf - -C "$tools"
  rm "$bundle"
  codeql="$tools/codeql/codeql"
fi

"$codeql" version --format=json | tee "$reports/codeql-version.json"
python3 - "$reports/codeql-version.json" "$version" <<'PY'
import json, sys
with open(sys.argv[1]) as file:
    if json.load(file)["version"] != sys.argv[2]:
        raise SystemExit("Unexpected CodeQL version")
PY

arch -x86_64 /usr/bin/true
xcodebuild -version
xcodebuild -resolvePackageDependencies \
  -project CloudNow.xcodeproj -scheme CloudNow \
  -clonedSourcePackagesDirPath "$temporary/codeql-packages"

printf -v build_command '%q ' xcodebuild build \
  -project CloudNow.xcodeproj -scheme CloudNow -configuration Release \
  -destination 'generic/platform=tvOS' \
  -derivedDataPath "$temporary/codeql-derived" \
  -clonedSourcePackagesDirPath "$temporary/codeql-packages" \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  ARCHS=arm64 CODE_SIGN_IDENTITY= CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO \
  SWIFT_OPTIMIZATION_LEVEL=-Onone \
  COMPILATION_CACHE_ENABLE_CACHING=NO SWIFT_ENABLE_COMPILE_CACHE=NO SWIFT_USE_INTEGRATED_DRIVER=NO

"$codeql" database create "$databases/swift" --language=swift \
  --source-root="$workspace" --command="$build_command" --threads=2

for language in python actions; do
  "$codeql" database create "$databases/$language" --language="$language" \
    --source-root="$workspace" --threads=2
done

for language in swift python actions; do
  "$codeql" database analyze "$databases/$language" --threads=2 --ram=4096 \
    --format=sarifv2.1.0 --output="$reports/$language.sarif"
  "$codeql" resolve database --format=json "$databases/$language" > "$reports/$language-database.json"
done

python3 - "$reports" <<'PY'
import json, pathlib, sys
directory = pathlib.Path(sys.argv[1])
for language in ("swift", "python", "actions"):
    with (directory / f"{language}.sarif").open() as file:
        report = json.load(file)
    runs = report.get("runs", [])
    if not runs:
        raise SystemExit(f"Empty SARIF run for {language}")
    print(f"{language}: {sum(len(run.get('results', [])) for run in runs)} findings")
PY
