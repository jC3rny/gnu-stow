#!/usr/bin/env bash
# Builds the release assets into dist/:
#   stow-VERSION.tar.gz      source tarball from `make dist`, as GNU publishes it
#   stow-VERSION-bin.tar.gz  stow built and installed under /usr/local
#   stow.ps1                 the PowerShell port
#   SHA256SUMS
# Run from the repository root of a full clone (make writes ChangeLog from git log).
set -euo pipefail

version=$(perl tools/get-version)
ps1_version=$(sed -n "s/^\$VERSION = '\(.*\)'\$/\1/p" stow.ps1)
if [ "$ps1_version" != "$version" ]; then
    echo "stow.ps1 says $ps1_version, configure.ac says $version" >&2
    exit 1
fi

# The default module dir is the build machine's versioned Perl site dir
# (e.g. /usr/local/share/perl/5.38.2), which other Perls don't search.
# A dir outside @INC makes make write `use lib` into bin/stow instead,
# so the installed tree works with any Perl.
autoreconf -iv
./configure --prefix=/usr/local --with-pmdir=/usr/local/share/stow PERL=/usr/bin/perl
make
make check
make dist-gzip

stage=$(mktemp -d)
make install DESTDIR="$stage"
rm -f "$stage/usr/local/share/info/dir"  # would replace the target's info index

rm -rf dist
mkdir dist
tar -C "$stage" --sort=name --owner=0 --group=0 --numeric-owner \
    -czf "dist/stow-$version-bin.tar.gz" usr
cp "stow-$version.tar.gz" stow.ps1 dist/
(cd dist && sha256sum -- * > SHA256SUMS)
rm -rf "$stage"

ls -l dist
