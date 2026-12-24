#!/bin/bash
# Runs GNU Stow (Perl, from this repository's sources) and stow.ps1 on
# identical trees and checks that exit code, stdout, stderr and the resulting
# tree are the same.
# Windows only: run from Git Bash with PowerShell 7 (pwsh) on PATH. Creating
# symbolic links needs Developer Mode or an elevated shell.
# usage: tests/compare-ps1.sh [case-name-regex]
REPO=$(cd "$(dirname "$0")/.." && pwd)
# Use the long form of the temp path: TEMP can be an 8.3 short path
# (C:\Users\RUNNER~1 on GitHub's runners), and Perl and pwsh report the long
# one, which normalize would not replace.
W=$(cygpath -u "$(cygpath -w -l "$(mktemp -d)")")
PERL=/usr/bin/perl  # Git for Windows' Perl, which makes native links with MSYS below
PS1FILE=$(cygpath -m "$REPO/stow.ps1")
export MSYS=winsymlinks:nativestrict
FILTER=${1:-.}
pass=0; fail=0; failed=()

# Generate bin/stow and lib/ from the .in files the way Makefile.am does.
version=$(cd "$REPO" && $PERL tools/get-version)
edit() {
    sed -e "s|@PERL@|$PERL|g" -e "s|@VERSION@|$version|g" \
        -e "s|@USE_LIB_PMDIR@|use lib \"$W/gnu/lib\";|g"
}
mkdir -p "$W/gnu/lib/Stow"
edit < "$REPO/bin/stow.in" > "$W/gnu/stow"
{ edit < "$REPO/lib/Stow.pm.in"; cat "$REPO/default-ignore-list"; } > "$W/gnu/lib/Stow.pm"
edit < "$REPO/lib/Stow/Util.pm.in" > "$W/gnu/lib/Stow/Util.pm"

run_gnu() { $PERL "$W/gnu/stow" "$@"; }
run_ps()  { MSYS2_ARG_CONV_EXCL='*' pwsh -NoProfile -File "$PS1FILE" "$@"; }

snapshot() {
    (cd "$1" && find . -mindepth 1 | LC_ALL=C sort | while IFS= read -r p; do
        if [ -L "$p" ]; then
            t=$(readlink "$p"); k=file; [ -d "$p" ] && k=dir; [ -e "$p" ] || k=dangling
            echo "l $p -> $t ($k)"
        elif [ -d "$p" ]; then echo "d $p"
        else echo "f $p $(md5sum < "$p" | cut -c1-8)"; fi
    done)
}

normalize() { # file root
    local r=$1 m w u
    m=$(cygpath -m "$r"); w=$(cygpath -w "$r"); u=$(cygpath -u "$w")
    sed -e "s#$m#ROOT#g" -e "s#$u#ROOT#g" -e "s#$r#ROOT#g" -e "s#$(printf '%s' "$w" | sed 's/\\/\\\\/g')#ROOT#g" \
        -e 's#stow\.ps1#stow#g' |
    # Perl joins the ignore patterns in hash order, which is random: sort the alternatives
    perl -pe 'if (/Ignore list regexp/) { s{\(([^()]*\|[^()]*)\)}{"(" . join("|", sort split /\|/, $1) . ")"}ge }'
}

# run_case NAME SETUP CWD [ENV=VALUE ...] -- ARGS...
run_case() {
    local name=$1 setup=$2 cwd=$3; shift 3
    [[ $name =~ $FILTER ]] || return 0
    local envs=()
    while [ $# -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
    shift
    local impl R
    for impl in gnu ps; do
        R=$W/cases/$name/$impl
        rm -rf "$R"; mkdir -p "$R"
        (cd "$R" && $setup)
        # shellcheck disable=SC2086
        (cd "$R/$cwd" && export HOME="$R/home" && for e in "${envs[@]}"; do export "$e"; done && run_$impl "$@" $EXTRA) > "$R.out" 2> "$R.err"
        echo "exit $?" > "$R.rc"
        snapshot "$R" > "$R.tree"
        for f in out err rc tree; do normalize "$R" < "$R.$f" > "$R.$f.n"; done
    done
    local G=$W/cases/$name/gnu P=$W/cases/$name/ps ok=1
    for f in rc out err tree; do
        if ! diff -q "$G.$f.n" "$P.$f.n" > /dev/null; then
            [ $ok = 1 ] && echo "FAIL $name"
            ok=0
            echo "  --- $f (< gnu, > ps)"
            diff "$G.$f.n" "$P.$f.n" | head -${DIFFLINES:-15} | sed 's/^/    /'
        fi
    done
    if [ $ok = 1 ]; then pass=$((pass+1)); echo "ok   $name ($(cat "$G.rc.n"), $(wc -l < "$G.err.n") msg lines)"
    else fail=$((fail+1)); failed+=("$name"); fi
}

# ---- fixtures ---------------------------------------------------------------
mk() { mkdir -p "$(dirname "$1")"; printf '%s\n' "${2:-$1}" > "$1"; }

pkg_a() {
    mk home/.dotfiles/a/dot-bashrc
    mk home/.dotfiles/a/dot-config/app/x.conf
    mk home/.dotfiles/a/dot-config/app/sub/y
    mk home/.dotfiles/a/README.md
    mk home/.dotfiles/a/.git/HEAD
    mk home/.dotfiles/a/notes~
}
pkg_b() { mk home/.dotfiles/b/dot-config/other/z; mk home/.dotfiles/b/bin/tool; }
pkg_c() { mk home/.dotfiles/c/dot-bashrc "c bashrc"; }

f_basic() { pkg_a; pkg_b; pkg_c; mkdir -p home/.config; mk home/.profile; }
f_empty_home() { pkg_a; }

# stowed state as stow would leave it
f_stowed_a() {
    f_basic
    ln -s .dotfiles/a/dot-bashrc home/.bashrc
    ln -s ../.dotfiles/a/dot-config/app home/.config/app
}
f_stowed_ab() { f_stowed_a; ln -s ../.dotfiles/b/dot-config/other home/.config/other; ln -s .dotfiles/b/bin home/bin; }
f_folded_config() { pkg_a; pkg_b; ln -s .dotfiles/a/dot-config home/.config; }
f_real_file() { f_basic; mk home/.bashrc "local bashrc"; }
f_abs_link() { f_basic; ln -s "$PWD/home/.dotfiles/a/dot-bashrc" home/.bashrc; }
f_dangling() {
    f_stowed_a
    ln -s ../.dotfiles/a/dot-config/gone home/.config/gone
    ln -s ../elsewhere/x home/.config/foreign
}
f_invalid_owned() { f_basic; ln -s .dotfiles/a/dot-bashrc-old home/.bashrc; }
f_local_ignore() { f_basic; printf '%s\n' '# comment' 'x\.conf   # trailing' '^/dot-bashrc' > home/.dotfiles/a/.stow-local-ignore; }
f_global_ignore() { f_basic; printf '%s\n' 'README.*' '\.git' > home/.stow-global-ignore; }
f_stowrc() {
    f_basic
    printf '%s\n' '--dotfiles --ignore=notes~' "--target='\$HOME'" > home/.dotfiles/.stowrc
}
f_stowrc_home() { f_basic; printf '%s\n' '--dotfiles' '-v' > home/.stowrc; }
f_nonstow() { f_basic; mk home/.config/.nonstow; }
f_marked() { f_basic; mkdir -p home/other-stow/p/dot-x; touch home/other-stow/.stow; mk home/other-stow/p/dot-x/f; ln -s other-stow/p/dot-x home/.x; mkdir -p home/.dotfiles/m/dot-x; mk home/.dotfiles/m/dot-x/g; }
f_abs_source() { f_basic; ln -s "$PWD/home/.profile" home/.dotfiles/c/dot-abs; }
f_dir_over_file() { f_basic; mk home/.config/app "file, not dir"; }
f_file_over_dir() { f_basic; mkdir -p home/.bashrc; }
f_stowdir_target() { pkg_a; }

f_sorting() { f_basic; for n in B a _x 0num Zed dot-Abc dot-abc é; do mk "home/.dotfiles/s/$n"; done; }
f_pkg_link() { f_basic; ln -s dot-config/app/x.conf home/.dotfiles/a/dot-xlink; ln -s dot-config home/.dotfiles/a/dot-cfglink; }
f_folded_a() { f_basic; rmdir home/.config; ln -s .dotfiles/a/dot-config home/.config; ln -s .dotfiles/a/dot-bashrc home/.bashrc; }
f_not_foldable() { f_stowed_ab; mk home/.config/local.conf; }
f_compat_nested() { f_stowed_ab; mkdir -p home/.local/share; mk home/.local/share/keep; }
f_stowrc_quotes() {
    f_basic
    printf '%s\n' "--dotfiles '--ignore=no tes~' \"--defer=\\.x\"" '--target=${HOME}' '-v' > home/.dotfiles/.stowrc
}
f_stowrc_undef() { f_basic; printf '%s\n' '--target=$NO_SUCH_VAR_X' > home/.dotfiles/.stowrc; }
f_stowrc_tilde() { f_basic; printf '%s\n' '--target=~' '--dotfiles' > home/.dotfiles/.stowrc; }
f_adopt_dir() { f_basic; mk home/.config/app/x.conf "local x"; mk home/.bashrc "local"; }

# ---- cases ------------------------------------------------------------------
run_case stow-dotfiles-v3       f_basic          home/.dotfiles -- --dotfiles -v3 a
run_case stow-plain-v2          f_basic          home/.dotfiles -- -v2 a
run_case stow-v5                f_basic          home/.dotfiles -- --dotfiles -v5 a b
run_case stow-v7                f_empty_home     home/.dotfiles -- --dotfiles --verbose=7 a
run_case simulate               f_basic          home/.dotfiles -- -n --dotfiles a b
run_case simulate-v2            f_basic          home/.dotfiles -- -nv2 --dotfiles a b
run_case two-packages           f_basic          home/.dotfiles -- --dotfiles -v2 a b
run_case restow-noop            f_stowed_a       home/.dotfiles -- -R --dotfiles -v3 a
run_case stow-again-noop        f_stowed_a       home/.dotfiles -- --dotfiles -v2 a
run_case unfold                 f_folded_config  home/.dotfiles -- --dotfiles -v3 b
run_case refold-delete          f_stowed_ab      home/.dotfiles -- -D --dotfiles -v3 b
run_case delete-all             f_stowed_ab      home/.dotfiles -- -D --dotfiles -v2 a b
run_case conflict-file          f_real_file      home/.dotfiles -- --dotfiles -v2 a c
run_case conflict-abs-link      f_abs_link       home/.dotfiles -- --dotfiles -v2 a
run_case unstow-abs-link        f_abs_link       home/.dotfiles -- -D --dotfiles -v2 a
run_case conflict-other-pkg     f_stowed_a       home/.dotfiles -- --dotfiles -v2 c
run_case defer                  f_stowed_a       home/.dotfiles -- --dotfiles -v2 '--defer=\.bash' c
run_case override               f_stowed_a       home/.dotfiles -- --dotfiles -v2 '--override=\.bash' c
run_case adopt                  f_real_file      home/.dotfiles -- --dotfiles --adopt -v2 a
run_case no-folding             f_basic          home/.dotfiles -- --dotfiles --no-folding -v2 a b
run_case ignore-option          f_basic          home/.dotfiles -- --dotfiles -v4 '--ignore=\.conf' --ignore 'y' a
run_case local-ignore           f_local_ignore   home/.dotfiles -- --dotfiles -v4 a
run_case global-ignore          f_global_ignore  home/.dotfiles -- --dotfiles -v2 a
run_case dangling-cleanup       f_dangling       home/.dotfiles -- -D --dotfiles -v3 a
run_case invalid-owned-replace  f_invalid_owned  home/.dotfiles -- --dotfiles -v2 a
run_case mixed-actions          f_stowed_ab      home/.dotfiles -- --dotfiles -v2 -D a -S c -R b
run_case compat-unstow          f_stowed_ab      home/.dotfiles -- -p -D --dotfiles -v3 a
run_case stowrc-cwd             f_stowrc         home/.dotfiles -- -v2 a
run_case stowrc-home            f_stowrc_home    home/.dotfiles -- a
run_case nonstow                f_nonstow        home/.dotfiles -- --dotfiles -v2 a
run_case marked-stow-dir        f_marked         home/.dotfiles -- --dotfiles -v5 m
run_case abs-source             f_abs_source     home/.dotfiles -- --dotfiles -v2 c
run_case dir-over-file          f_dir_over_file  home/.dotfiles -- --dotfiles a
run_case file-over-dir          f_file_over_dir  home/.dotfiles -- --dotfiles a
run_case explicit-d-t           f_basic          home           -- -d .dotfiles -t . --dotfiles -v2 a
run_case relative-d             f_basic          .              -- -d home/.dotfiles --dotfiles -v2 a
run_case dir-dot                f_stowdir_target home/.dotfiles -- -d . -v2 a
run_case stow-dir-env           f_basic          .              STOW_DIR=home/.dotfiles -- --dotfiles -v2 a
run_case trailing-slash         f_basic          home/.dotfiles -- --dotfiles a/
run_case slash-in-name          f_basic          home/.dotfiles -- --dotfiles a/b
run_case no-such-package        f_basic          home/.dotfiles -- --dotfiles nope
run_case no-packages            f_basic          home/.dotfiles -- --dotfiles
run_case bad-dir                f_basic          home/.dotfiles -- -d nonexistent a
run_case bad-target             f_basic          home/.dotfiles -- --target=nonexistent a
run_case missing-arg            f_basic          home/.dotfiles -- a -t
run_case unknown-opts           f_basic          home/.dotfiles -- --xyz -q --de --dotfiles=1 --verbose=x a
run_case abbreviations          f_basic          home/.dotfiles -- --dot --sim --verb --verb=2 a
run_case bundles                f_basic          home/.dotfiles -- -nvv -v --verbose 2 --dotfiles a
run_case help                   f_basic          home/.dotfiles -- --help
run_case version                f_basic          home/.dotfiles -- -V
run_case dashdash               f_basic          home/.dotfiles -- --dotfiles -- a

run_case sorting                f_sorting        home/.dotfiles -- --dotfiles -v2 s
run_case pkg-internal-links     f_pkg_link       home/.dotfiles -- --dotfiles -v2 a
run_case restow-folded          f_folded_a       home/.dotfiles -- -R --dotfiles -v3 a
run_case stow-b-into-folded     f_folded_a       home/.dotfiles -- --dotfiles -v4 b
run_case not-foldable           f_not_foldable   home/.dotfiles -- -D --dotfiles -v3 b
run_case delete-not-stowed      f_basic          home/.dotfiles -- -D --dotfiles -v3 a
run_case no-folding-delete      f_stowed_ab      home/.dotfiles -- -D --dotfiles --no-folding -v3 b
run_case compat-nested          f_compat_nested  home/.dotfiles -- -p -D --dotfiles -v3 b
run_case stowrc-quotes          f_stowrc_quotes  home/.dotfiles -- a
run_case stowrc-undef-var       f_stowrc_undef   home/.dotfiles -- a
run_case stowrc-tilde           f_stowrc_tilde   home/.dotfiles -- -v a
run_case simulate-conflict      f_real_file      home/.dotfiles -- -n -v --dotfiles a
run_case adopt-mixed            f_adopt_dir      home/.dotfiles -- --dotfiles --adopt -v2 a
run_case override-dir           f_stowed_ab      home/.dotfiles -- --dotfiles -v2 --override=.config b
run_case verbose-next-arg       f_basic          home/.dotfiles -- -v 3 --dotfiles a
run_case verbose-bundle-num     f_basic          home/.dotfiles -- -v2n --dotfiles a
run_case delete-then-stow-same  f_stowed_a       home/.dotfiles -- --dotfiles -v2 -D a -S a

echo "== $pass passed, $fail failed ${failed[*]}"
if [ "$fail" -gt 0 ]; then
    echo "trees and outputs kept in $W"
    exit 1
fi
rm -rf "$W"
