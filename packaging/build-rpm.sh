#!/usr/bin/env bash
# Build bounce-bash noarch RPM and generate a YUM/DNF repository directory.
set -euo pipefail

ROOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
SPEC_FILE="$ROOT_DIR/packaging/bounce-bash.spec"
OUT_DIR="${1:-$ROOT_DIR/dist/site}"
REPO_BASEURL="${REPO_BASEURL:-https://prashantsinghtomar8695.github.io/bounce_game/rpm/}"

_spec_field() {
  local key="$1" line val
  while IFS= read -r line; do
    if [[ "$line" == "${key}:"* ]]; then
      val="${line#"${key}:"}"
      read -r val <<< "$val"
      printf '%s\n' "$val"
      return 0
    fi
  done < "$SPEC_FILE"
  return 1
}

NAME="$(_spec_field Name)"
VERSION="$(_spec_field Version)"
[[ -n "$NAME" && -n "$VERSION" ]] || { echo "Failed to parse Name/Version from $SPEC_FILE" >&2; exit 1; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bounce-rpm.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/rpmbuild"/{BUILD,BUILDROOT,RPMS,SOURCES,SPECS,SRPMS}

tar -C "$ROOT_DIR" \
  --transform="s,^,${NAME}-${VERSION}/," \
  -czf "$WORK/rpmbuild/SOURCES/${NAME}-${VERSION}.tar.gz" \
  bounce_bash.sh assets tests/test_assets.sh README.md LICENSE

rpmbuild --define "_topdir $WORK/rpmbuild" -bb "$SPEC_FILE"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/rpm/noarch"
cp "$WORK/rpmbuild/RPMS/noarch/${NAME}-${VERSION}"-*.noarch.rpm "$OUT_DIR/rpm/noarch/"

createrepo_c "$OUT_DIR/rpm"

cat > "$OUT_DIR/bounce-bash.repo" <<EOF
[bounce-bash]
name=Bounce Bash RPM Repository
baseurl=${REPO_BASEURL}
enabled=1
gpgcheck=0
repo_gpgcheck=0
EOF

cat > "$OUT_DIR/index.html" <<'EOF'
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>Bounce Bash RPM Repository</title>
</head>
<body>
  <h1>Bounce Bash RPM Repository</h1>
  <p>Install on Fedora, RHEL, Rocky Linux, or AlmaLinux using <code>dnf</code> or <code>yum</code>:</p>
  <pre>sudo curl -fsSL https://prashantsinghtomar8695.github.io/bounce_game/bounce-bash.repo \
  -o /etc/yum.repos.d/bounce-bash.repo
sudo dnf install -y bounce-bash   # or: sudo yum install -y bounce-bash
bounce-bash</pre>
  <ul>
    <li><a href="bounce-bash.repo">bounce-bash.repo</a></li>
    <li><a href="rpm/">rpm/</a></li>
    <li><a href="https://github.com/PrashantSinghTomar8695/bounce_game">GitHub Repository</a></li>
  </ul>
</body>
</html>
EOF

printf 'Built RPM repository in %s\n' "$OUT_DIR"
ls -la "$OUT_DIR/rpm/noarch/"
