# GNU Stow - manage farms of symbolic links, ported to PowerShell
# Copyright (C) 1993, 1994, 1995, 1996 by Bob Glickstein
# Copyright (C) 2000, 2001 Guillaume Morin
# Copyright (C) 2007 Kahlil Hodgson
# Copyright (C) 2011 Adam Spiers
# Copyright (C) 2026 Jan Černý
#
# Ported from GNU Stow 2.4.1 (bin/stow.in, lib/Stow.pm.in,
# lib/Stow/Util.pm.in) to PowerShell by Jan Černý, 2026-12-22.
# This port is not part of GNU Stow.
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful, but
# WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE. See the GNU
# General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program. If not, see https://www.gnu.org/licenses/.

<#
.SYNOPSIS
    GNU Stow 2.4.1 ported to PowerShell, for Windows.
.DESCRIPTION
    A function-by-function port of bin/stow.in, lib/Stow.pm.in and lib/Stow/Util.pm.in
    from GNU Stow 2.4.1. The command line, .stowrc files, STOW_DIR, defaults,
    algorithm and messages are those of GNU Stow, so its manual applies; run
    `stow.ps1 --help` for usage. Function names follow the Perl source, so the two
    can be compared side by side.

    What differs is only what Windows needs:
    - Creating symbolic links needs Developer Mode or an elevated shell.
    - Links are written with \, which Windows needs to follow a relative link, and
      read back with /, so stow sees the same paths as on Linux.
    - A path is absolute if it starts with / or a drive letter.
    - ~ at the start of a -d or -t value is expanded, as a POSIX shell would do.
    - Without HOME, the user profile directory is used.
    - Package names can't contain \ either.
    - Fatal errors exit with errno like Perl's die; it is set only by failed system
      calls (Windows errors mapped to POSIX ones), so it is 255 more often.
.EXAMPLE
    PS> cd ~\.dotfiles
    PS> .\stow.ps1 --dotfiles -nv ssh

    Shows what stowing the ssh package into the parent directory would do.
#>
#Requires -Version 7.2

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ProgramName = [IO.Path]::GetFileName($PSCommandPath)
$VERSION = '2.4.1'
$HomeDir = $(if ($env:HOME) { $env:HOME } else { $HOME }) -replace '\\', '/'

$Cwd = $null      # current directory, / separated (stow chdirs; .NET doesn't follow PowerShell's location)
$Errno = ''       # Perl's $! as text: of the last failed system call
$ErrnoCode = 0    # Perl's $! as number: die() exits with it, or with 255 if not set
$Died = $null     # message passed to die()
$Exit = $null     # stdout text and exit code of usage() and version()
$Self = $null     # the Stow object


# ===== Perl and POSIX on Windows ============================================

$StdErr = [Console]::Error
if ([Console]::IsErrorRedirected) {
    # like Perl's output of file names: UTF-8, not the console code page
    $StdErr = [IO.StreamWriter]::new([Console]::OpenStandardError(), [Text.UTF8Encoding]::new($false))
    $StdErr.AutoFlush = $true
    $StdErr.NewLine = "`n"
}

function warn([string]$msg) { $StdErr.WriteLine($msg) }

function die([string]$msg) {
    $script:Died = $msg
    throw $msg
}

function Get-Exception($err) {
    $ex = $err.Exception
    while ($ex -is [Management.Automation.MethodInvocationException] -and $ex.InnerException) { $ex = $ex.InnerException }
    $ex
}

function Get-Win32Error($err) {
    $ex = Get-Exception $err
    if ((($ex.HResult -shr 16) -band 0xFFFF) -eq 0x8007) { return $ex.HResult -band 0xFFFF }
    0
}

function Get-Errno($err) {
    $code = Get-Win32Error $err
    if ($code) { return [ComponentModel.Win32Exception]::new($code).Message }
    (Get-Exception $err).Message
}

$PosixErrors = @{
    1  = 'Operation not permitted'
    2  = 'No such file or directory'
    13 = 'Permission denied'
    16 = 'Device or resource busy'
    17 = 'File exists'
    20 = 'Not a directory'
    21 = 'Is a directory'
    22 = 'Invalid argument'
    39 = 'Directory not empty'
}
$Win32ToPosix = @{ 2 = 2; 3 = 2; 5 = 13; 32 = 16; 80 = 17; 145 = 39; 183 = 17; 267 = 20; 1314 = 1 }

function Set-Errno([int]$code) {
    $script:ErrnoCode = $code
    $script:Errno = $PosixErrors[$code]
}

function Set-ErrnoFrom($err) {
    # $! after a failed .NET call: the POSIX error for the Windows one
    $code = Get-Win32Error $err
    if ($Win32ToPosix.ContainsKey($code)) {
        Set-Errno $Win32ToPosix[$code]
    }
    else {
        $script:ErrnoCode = 0
        $script:Errno = Get-Errno $err
    }
    if ($code -eq 1314) { $script:Errno += '; creating symbolic links needs Developer Mode or an elevated shell' }
}

function Get-FsPath([string]$path) {
    # a path relative to the current directory as a full Windows path
    [IO.Path]::GetFullPath($path, $script:Cwd)
}

function Test-AbsPath([string]$path) {
    # Perl: m{\A/}
    $path -match '^(/|[A-Za-z]:)'
}

function ConvertFrom-LinkTarget([string]$target) {
    ($target -replace '^\\\\\?\\UNC\\', '\\' -replace '^\\(\\\?|\?\?)\\', '') -replace '\\', '/'
}

function Get-PhysicalPath([string]$path, [int]$depth = 0) {
    # what getcwd() returns after chdir: links resolved, names in their real case
    $full = [IO.Path]::GetFullPath($path)
    $root = [IO.Path]::GetPathRoot($full)
    $current = $(if ($root -match '^[a-z]:') { $root.Substring(0, 1).ToUpperInvariant() + $root.Substring(1) } else { $root })
    foreach ($name in $full.Substring($root.Length).Split([char[]]'\/', [StringSplitOptions]::RemoveEmptyEntries)) {
        $found = @(try { [IO.DirectoryInfo]::new($current).GetFileSystemInfos($name) } catch { })
        if ($found.Count -eq 0) {
            $current = [IO.Path]::Combine($current, $name)
        }
        elseif ($found[0].LinkTarget -and $depth -lt 40) {
            $link = ConvertFrom-LinkTarget $found[0].LinkTarget
            $current = Get-PhysicalPath ([IO.Path]::GetFullPath($link, $current)) ($depth + 1)
        }
        else {
            $current = $found[0].FullName
        }
    }
    $current = $current -replace '\\', '/'
    if ($current.Length -gt 3) { $current = $current.TrimEnd('/') }
    $current
}

function Get-LStat([string]$path) {
    # lstat(): the entry itself, links not followed; $null if there is nothing
    if (-not $path) { return $null }
    $full = Get-FsPath $path
    $info = [IO.FileInfo]::new($full)
    if ([int]$info.Attributes -eq -1) { return $null }
    if ($info.Attributes -band [IO.FileAttributes]::Directory) { return [IO.DirectoryInfo]::new($full) }
    $info
}

function Get-Stat([string]$path) {
    # stat(): links followed; $null if there is nothing or the link dangles
    $info = Get-LStat $path
    if ($info -and $info.LinkTarget) {
        try { $info = $info.ResolveLinkTarget($true) } catch { return $null }
        if (-not $info -or -not $info.Exists) { return $null }
    }
    $info
}

function filetest_l([string]$path) { $info = Get-LStat $path; [bool]($info -and $info.LinkTarget) }
function filetest_e([string]$path) { $null -ne (Get-Stat $path) }
function filetest_d([string]$path) { (Get-Stat $path) -is [IO.DirectoryInfo] }
function filetest_r([string]$path) { (Get-Stat $path) -is [IO.FileInfo] }

function perl_readlink([string]$path) {
    $info = Get-LStat $path
    if (-not $info) { Set-Errno 2; return $null }
    if (-not $info.LinkTarget) { Set-Errno 22; return $null }
    ConvertFrom-LinkTarget $info.LinkTarget
}

function perl_readdir([string]$path) {
    # opendir + readdir + sort: the names without . and .., in Perl's sort order; $null on error
    try { $names = [IO.Directory]::GetFileSystemEntries((Get-FsPath $path)) }
    catch { Set-ErrnoFrom $_; return $null }
    for ($i = 0; $i -lt $names.Count; $i++) { $names[$i] = [IO.Path]::GetFileName($names[$i]) }
    [Array]::Sort($names, [StringComparer]::Ordinal)
    , $names
}

function perl_symlink([string]$oldfile, [string]$newfile) {
    # a directory link if the target is a directory, as Windows needs to know
    $path = Get-FsPath $newfile
    $target = $oldfile -replace '/', '\'
    try {
        $resolved = [IO.Path]::GetFullPath($target, [IO.Path]::GetDirectoryName($path))
        if ([IO.Directory]::Exists($resolved)) { $null = [IO.Directory]::CreateSymbolicLink($path, $target) }
        else { $null = [IO.File]::CreateSymbolicLink($path, $target) }
        $true
    }
    catch { Set-ErrnoFrom $_; $false }
}

function perl_unlink([string]$path) {
    $info = Get-LStat $path
    if (-not $info) { Set-Errno 2; return $false }
    if ($info -is [IO.DirectoryInfo] -and -not $info.LinkTarget) { Set-Errno 21; return $false }
    try {
        if ($info -is [IO.DirectoryInfo]) { [IO.Directory]::Delete($info.FullName, $false) }
        else { [IO.File]::Delete($info.FullName) }
        $true
    }
    catch { Set-ErrnoFrom $_; $false }
}

function perl_mkdir([string]$path) {
    $full = Get-FsPath $path
    if (Get-LStat $path) { Set-Errno 17; return $false }
    if (-not [IO.Directory]::Exists([IO.Path]::GetDirectoryName($full))) { Set-Errno 2; return $false }
    try { $null = [IO.Directory]::CreateDirectory($full); $true }
    catch { Set-ErrnoFrom $_; $false }
}

function perl_rmdir([string]$path) {
    $info = Get-LStat $path
    if (-not $info) { Set-Errno 2; return $false }
    if ($info -isnot [IO.DirectoryInfo] -or $info.LinkTarget) { Set-Errno 20; return $false }
    try { [IO.Directory]::Delete($info.FullName, $false); $true }
    catch { Set-ErrnoFrom $_; $false }
}

function perl_move([string]$src, [string]$dst) {
    # File::Copy::move
    try { [IO.File]::Move((Get-FsPath $src), (Get-FsPath $dst), $true); $true }
    catch { Set-ErrnoFrom $_; $false }
}

function canonpath([string]$path) {
    # File::Spec::Unix->canonpath
    $path = $path -creplace '/{2,}', '/'
    $path = $path -creplace '(?:/\.)+(?:/|\z)', '/'
    if ($path -cne './') { $path = $path -creplace '^(?:\./)+', '' }
    $path = $path -creplace '^/(?:\.\./)+', '/'
    $path = $path -creplace '^/\.\.$', '/'
    if ($path -cne '/') { $path = $path -creplace '/\z', '' }
    $path
}

function abs2rel([string]$path, [string]$base) {
    # File::Spec->abs2rel
    [IO.Path]::GetRelativePath($base, $path) -replace '\\', '/'
}

function quotemeta([string]$text) {
    $text -creplace '([^A-Za-z0-9_])', '\$1'
}

function Format-Qr([regex]$regex) {
    # how Perl prints a qr// object
    "(?^:$regex)"
}

function Sort-Ordinal($items) {
    # Perl's sort
    $sorted = [string[]]@($items)
    [Array]::Sort($sorted, [StringComparer]::Ordinal)
    , $sorted
}


# ===== lib/Stow/Util.pm =====================================================

$debug_level = 0

function error([string]$msg) {
    die "stow: ERROR: $msg`n"
}

function set_debug_level([int]$level) {
    $script:debug_level = $level
}

function debug([int]$level, [int]$indent_level, [string]$msg) {
    if ($script:debug_level -ge $level) {
        warn (('    ' * $indent_level) + $msg)
    }
}

$UpdirRegex = [regex]'(^|/)(?!\.\.)[^/]+/\.\.(/|$)'

function join_paths {
    debug 5 5 "| Joining: $($args -join ' ')"
    $result = ''
    foreach ($part in $args) {
        if ($null -eq $part -or "$part".Length -eq 0) { continue }  # probably shouldn't happen?
        $part = canonpath "$part"
        if (Test-AbsPath $part) {
            $result = $part # absolute path, so ignore all previous parts
        }
        else {
            if ($result.Length -and $result -cne '/') { $result += '/' }
            $result += $part
        }
        debug 7 6 "| Join now: $result"
    }
    debug 6 5 "| Joined: $result"

    # Need this to remove any initial ./
    $result = canonpath $result

    # remove foo/..
    while ($UpdirRegex.IsMatch($result)) { $result = $UpdirRegex.Replace($result, '$1', 1) }
    debug 6 5 "| After .. removal: $result"

    $result = canonpath $result
    debug 5 5 "| Final join: $result"
    $result
}

function parent {
    $path = $args -join '/'
    $elts = [Collections.Generic.List[string]]::new([regex]::Split($path, '/+'))
    while ($elts.Count -and $elts[$elts.Count - 1] -ceq '') { $elts.RemoveAt($elts.Count - 1) }
    if ($elts.Count) { $elts.RemoveAt($elts.Count - 1) }
    $elts -join '/'
}

function canon_path([string]$path) {
    $cwd = getcwd
    if (-not $path -or -not [IO.Directory]::Exists((Get-FsPath $path))) {
        Set-Errno $(if (Get-Stat $path) { 20 } else { 2 })
        error "canon_path: cannot chdir to $path from $cwd"
    }
    Get-PhysicalPath (Get-FsPath $path)
}

function getcwd { $script:Cwd }

function restore_cwd([string]$prev) {
    $script:Cwd = $prev
}

function adjust_dotfile([string]$pkg_node) {
    $pkg_node -creplace '^dot-([^.])', '.$1'
}

function unadjust_dotfile([string]$target_node) {
    if ($target_node -cmatch '^\.\.?$') { return $target_node }
    $target_node -creplace '^\.', 'dot-'
}


# ===== lib/Stow.pm ==========================================================

$LOCAL_IGNORE_FILE = '.stow-local-ignore'
$GLOBAL_IGNORE_FILE = '.stow-global-ignore'

$DEFAULT_OPTIONS = [ordered]@{
    conflicts    = 0
    simulate     = 0
    verbose      = 0
    paranoid     = 0
    compat       = 0
    test_mode    = 0
    dotfiles     = 0
    adopt        = 0
    'no-folding' = 0
    ignore       = @()
    override     = @()
    defer        = @()
}

function new_Stow([hashtable]$opts) {
    $opts = $opts.Clone()
    $new = @{ action_count = 0 }
    foreach ($required_arg in 'dir', 'target') {
        if (-not $opts.ContainsKey($required_arg)) { die "Stow->new() called without '$required_arg' parameter`n" }
        $new[$required_arg] = $opts[$required_arg]
        $opts.Remove($required_arg)
    }
    foreach ($opt in $DEFAULT_OPTIONS.Keys) {
        if ($opts.ContainsKey($opt)) { $new[$opt] = $opts[$opt] } else { $new[$opt] = $DEFAULT_OPTIONS[$opt] }
        $opts.Remove($opt)
    }
    if ($opts.Count) {
        die "Stow->new() called with unrecognised parameter(s): $($opts.Keys -join ', ')`n"
    }
    $script:Self = $new
    set_debug_level (get_verbosity)
    set_stow_dir
    init_state
}

function get_verbosity {
    [int]$Self.verbose
}

function set_stow_dir([string]$dir) {
    if ($dir) { $Self.dir = $dir }
    $stow_dir = canon_path $Self.dir
    $target = canon_path $Self.target
    $Self.stow_path = abs2rel $stow_dir $target
    debug 2 0 "stow dir is $stow_dir"
    debug 2 0 "stow dir path relative to target $target is $($Self.stow_path)"
}

function init_state {
    $Self.conflicts = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $Self.conflict_count = 0
    $Self.pkgs_to_stow = @()
    $Self.pkgs_to_delete = @()
    $Self.tasks = [Collections.Generic.List[object]]::new()
    $Self.dir_task_for = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    $Self.link_task_for = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
}

function plan_unstow([string[]]$packages) {
    if (@($packages).Count -eq 0) { return }
    debug 2 0 "Planning unstow of: $($packages -join ' ') ..."
    within_target_do {
        foreach ($package in $packages) {
            $pkg_path = join_paths $Self.stow_path $package
            if (-not (filetest_d $pkg_path)) {
                if (-not (Get-Stat $pkg_path)) { Set-Errno 2 }
                error "The stow directory $($Self.stow_path) does not contain package $package"
            }
            debug 2 0 "Planning unstow of package $package..."
            unstow_contents $package '.' '.'
            debug 2 0 "Planning unstow of package $package... done"
            $Self.action_count++
        }
    }
}

function plan_stow([string[]]$packages) {
    if (@($packages).Count -eq 0) { return }
    debug 2 0 "Planning stow of: $($packages -join ' ') ..."
    within_target_do {
        foreach ($package in $packages) {
            $pkg_path = join_paths $Self.stow_path $package
            if (-not (filetest_d $pkg_path)) {
                if (-not (Get-Stat $pkg_path)) { Set-Errno 2 }
                error "The stow directory $($Self.stow_path) does not contain package $package"
            }
            debug 2 0 "Planning stow of package $package..."
            stow_contents $Self.stow_path $package '.' '.'
            debug 2 0 "Planning stow of package $package... done"
            $Self.action_count++
        }
    }
}

function within_target_do([scriptblock]$code) {
    $cwd = getcwd
    if (-not $Self.target -or -not [IO.Directory]::Exists((Get-FsPath $Self.target))) {
        Set-Errno $(if (Get-Stat $Self.target) { 20 } else { 2 })
        error "Cannot chdir to target tree: $($Self.target) ($Errno)"
    }
    $script:Cwd = Get-PhysicalPath (Get-FsPath $Self.target)
    debug 3 0 "cwd now $($Self.target)"

    & $code

    restore_cwd $cwd
    debug 3 0 "cwd restored to $cwd"
}

function stow_contents([string]$stow_path, [string]$package, [string]$pkg_subdir, [string]$target_subdir) {
    # Stow.pm passes $pkg_subdir here, not $target_subdir
    if (should_skip_target $pkg_subdir) { return }

    $cwd = getcwd
    $msg = "Stowing contents of $stow_path / $package / $pkg_subdir (cwd=$cwd)"
    $msg = $msg -creplace ([regex]::Escape($HomeDir) + '(/|$)'), '~$1'
    debug 3 0 $msg
    debug 4 1 "target subdir is $target_subdir"

    $pkg_path_from_cwd = join_paths $stow_path $package $pkg_subdir

    if (-not (is_a_node $target_subdir)) {
        error "stow_contents() called with non-directory target: $target_subdir"
    }

    $listing = perl_readdir $pkg_path_from_cwd
    if ($null -eq $listing) { error "cannot read directory: $pkg_path_from_cwd ($Errno)" }

    foreach ($node in $listing) {
        $package_node_path = join_paths $pkg_subdir $node
        $target_node = $node
        $target_node_path = join_paths $target_subdir $target_node
        if (ignore $stow_path $package $target_node_path) { continue }

        if ($Self.dotfiles) {
            $adjusted = adjust_dotfile $node
            if ($adjusted -cne $node) {
                debug 4 1 "Adjusting: $node => $adjusted"
                $target_node = $adjusted
                $target_node_path = join_paths $target_subdir $target_node
            }
        }

        stow_node $stow_path $package $package_node_path $target_node_path
    }
}

function stow_node([string]$stow_path, [string]$package, [string]$pkg_subpath, [string]$target_subpath) {
    debug 3 0 "Stowing entry $stow_path / $package / $pkg_subpath"

    $pkg_path_from_cwd = join_paths $stow_path $package $pkg_subpath

    # Don't try to stow absolute symlinks (they can't be unstowed)
    if (filetest_l $pkg_path_from_cwd) {
        $link_dest = read_a_link $pkg_path_from_cwd
        if (Test-AbsPath $link_dest) {
            conflict 'stow' $package "source is an absolute symlink $pkg_path_from_cwd => $link_dest"
            debug 3 0 'Absolute symlinks cannot be unstowed'
            return
        }
    }

    # How many directories deep are we?
    $level = $pkg_subpath.Split('/').Count - 1
    debug 2 1 "level of $pkg_subpath is $level"

    # Calculate the destination of the link which would need to be created
    $link_dest = join_paths ('../' * $level) $pkg_path_from_cwd
    debug 4 1 "link destination $link_dest"

    # Does the target already exist?
    if (is_a_link $target_subpath) {
        # Where is the link pointing?
        $existing_link_dest = read_a_link $target_subpath
        if (-not $existing_link_dest) {
            error "Could not read link: $target_subpath"
        }
        debug 4 1 "Evaluate existing link: $target_subpath => $existing_link_dest"

        # Does it point to a node under any stow directory?
        $existing_pkg_path_from_cwd, $existing_stow_path, $existing_package = find_stowed_path $target_subpath $existing_link_dest
        if (-not $existing_pkg_path_from_cwd) {
            conflict 'stow' $package "existing target is not owned by stow: $target_subpath"
            return
        }

        # Does the existing $target_subpath actually point to anything?
        if (is_a_node $existing_pkg_path_from_cwd) {
            if ($existing_link_dest -ceq $link_dest) {
                debug 2 0 "--- Skipping $target_subpath as it already points to $link_dest"
            }
            elseif (defer $target_subpath) {
                debug 2 0 "--- Deferring installation of: $target_subpath"
            }
            elseif (override $target_subpath) {
                debug 2 0 "--- Overriding installation of: $target_subpath"
                do_unlink $target_subpath
                do_link $link_dest $target_subpath
            }
            elseif ((is_a_dir (join_paths (parent $target_subpath) $existing_link_dest)) -and
                    (is_a_dir (join_paths (parent $target_subpath) $link_dest))) {

                # If the existing link points to a directory,
                # and the proposed new link points to a directory,
                # then we can unfold (split open) the tree at that point

                debug 2 0 "--- Unfolding $target_subpath which was already owned by $existing_package"
                do_unlink $target_subpath
                do_mkdir $target_subpath
                stow_contents $existing_stow_path $existing_package $pkg_subpath $target_subpath
                stow_contents $Self.stow_path $package $pkg_subpath $target_subpath
            }
            else {
                conflict 'stow' $package ("existing target is stowed to a different package: " +
                    "$target_subpath => $existing_link_dest")
            }
        }
        else {
            # The existing link is invalid, so replace it with a good link
            debug 2 0 "--- replacing invalid link: $target_subpath"
            do_unlink $target_subpath
            do_link $link_dest $target_subpath
        }
    }
    elseif (is_a_node $target_subpath) {
        debug 4 1 "Evaluate existing node: $target_subpath"
        if (is_a_dir $target_subpath) {
            if (-not (filetest_d $pkg_path_from_cwd)) {
                # FIXME: why wasn't this ever needed before?
                conflict 'stow' $package "cannot stow non-directory $pkg_path_from_cwd over existing directory target $target_subpath"
            }
            else {
                stow_contents $Self.stow_path $package $pkg_subpath $target_subpath
            }
        }
        else {
            # If we're here, $target_subpath is not a current or
            # planned directory.

            if ($Self.adopt) {
                if (filetest_d $pkg_path_from_cwd) {
                    conflict 'stow' $package "cannot stow directory $pkg_path_from_cwd over existing non-directory target $target_subpath"
                }
                else {
                    do_mv $target_subpath $pkg_path_from_cwd
                    do_link $link_dest $target_subpath
                }
            }
            else {
                conflict 'stow' $package "cannot stow $pkg_path_from_cwd over existing target $target_subpath since neither a link nor a directory and --adopt not specified"
            }
        }
    }
    elseif ($Self['no-folding'] -and (filetest_d $pkg_path_from_cwd) -and -not (filetest_l $pkg_path_from_cwd)) {
        do_mkdir $target_subpath
        stow_contents $Self.stow_path $package $pkg_subpath $target_subpath
    }
    else {
        do_link $link_dest $target_subpath
    }
}

function should_skip_target([string]$target) {
    # Don't try to remove anything under a stow directory
    if ($target -ceq $Self.stow_path) {
        warn "WARNING: skipping target which was current stow directory $target"
        return 1
    }

    if (marked_stow_dir $target) {
        warn "WARNING: skipping marked Stow directory $target"
        return 1
    }

    if (filetest_e (join_paths $target '.nonstow')) {
        warn "WARNING: skipping protected directory $target"
        return 1
    }

    debug 4 1 "$target not protected; shouldn't skip"
    return 0
}

function marked_stow_dir([string]$dir) {
    if (filetest_e (join_paths $dir '.stow')) {
        debug 5 5 "> $dir contained .stow"
        return 1
    }
    return 0
}

function unstow_contents([string]$package, [string]$pkg_subdir, [string]$target_subdir) {
    if (should_skip_target $target_subdir) { return }

    $cwd = getcwd
    $msg = "Unstowing contents of $($Self.stow_path) / $package / $pkg_subdir (cwd=$cwd" + $(if ($Self.compat) { ', compat' } else { '' }) + ')'
    $msg = $msg.Replace("$HomeDir/", '~/')
    debug 3 0 $msg
    debug 4 1 "target subdir is $target_subdir"

    # Calculate the path to the package directory or sub-directory
    # or file which is being unstowed, relative to the current
    # working directory (the target directory).
    $pkg_path_from_cwd = join_paths $Self.stow_path $package $pkg_subdir

    if ($Self.compat) {
        # In compat mode we traverse the target tree not the source tree,
        # so we're unstowing a directory not a file.
        if (-not (filetest_d $target_subdir)) {
            error "unstow_contents() in compat mode called with non-directory target: $target_subdir"
        }
    }
    else {
        # We traverse the package installation image tree not the
        # target tree, so $pkg_path_from_cwd must be a directory.
        if (-not (filetest_d $pkg_path_from_cwd)) {
            error "unstow_contents() called with non-directory path: $pkg_path_from_cwd"
        }

        # When called at the top level, $target_subdir should exist.  And
        # unstow_node() should only call this via mutual recursion if
        # $target_subdir exists.
        if (-not (is_a_node $target_subdir)) {
            error "unstow_contents() called with invalid target: $target_subdir"
        }
    }

    $dir = $(if ($Self.compat) { $target_subdir } else { $pkg_path_from_cwd })
    $listing = perl_readdir $dir
    if ($null -eq $listing) { error "cannot read directory: $dir ($Errno)" }

    foreach ($node in $listing) {
        $package_node = $node
        $target_node = $node
        $target_node_path = join_paths $target_subdir $target_node

        if (ignore $Self.stow_path $package $target_node_path) { continue }

        if ($Self.dotfiles) {
            if ($Self.compat) {
                # $node is in the target tree, so we need to reverse
                # adjust any .* files in case they came from a dot-*
                # file.
                $adjusted = unadjust_dotfile $node
                if ($adjusted -cne $node) {
                    debug 4 1 "Reverse adjusting: $node => $adjusted"
                    $package_node = $adjusted
                }
            }
            else {
                # $node is in the package tree, so adjust any dot-*
                # files for the target.
                $adjusted = adjust_dotfile $node
                if ($adjusted -cne $node) {
                    debug 4 1 "Adjusting: $node => $adjusted"
                    $target_node = $adjusted
                    $target_node_path = join_paths $target_subdir $target_node
                }
            }
        }
        $package_node_path = join_paths $pkg_subdir $package_node

        unstow_node $package $package_node_path $target_node_path
    }

    if (-not $Self.compat -and (filetest_d $target_subdir)) {
        cleanup_invalid_links $target_subdir
    }
}

function unstow_node([string]$package, [string]$pkg_subpath, [string]$target_subpath) {
    debug 3 0 "Unstowing entry from target: $target_subpath"
    debug 4 1 "Package entry: $($Self.stow_path) / $package / $pkg_subpath"

    # Does the target exist?
    if (is_a_link $target_subpath) {
        unstow_link_node $package $pkg_subpath $target_subpath
    }
    elseif (filetest_d $target_subpath) {
        unstow_contents $package $pkg_subpath $target_subpath

        # This action may have made the parent directory foldable
        $parent_in_pkg = foldable $target_subpath
        if ($parent_in_pkg) {
            fold_tree $target_subpath $parent_in_pkg
        }
    }
    elseif (filetest_e $target_subpath) {
        debug 2 1 "$target_subpath doesn't need to be unstowed"
    }
    else {
        debug 2 1 "$target_subpath did not exist to be unstowed"
    }
}

function unstow_link_node([string]$package, [string]$pkg_subpath, [string]$target_subpath) {
    debug 4 2 "Evaluate existing link: $target_subpath"

    # Where is the link pointing?
    $link_dest = read_a_link $target_subpath
    if (-not $link_dest) {
        error "Could not read link: $target_subpath"
    }

    if (Test-AbsPath $link_dest) {
        warn "Ignoring an absolute symlink: $target_subpath => $link_dest"
        return
    }

    # Does it point to a node under any stow directory?
    $existing_pkg_path_from_cwd, $existing_stow_path, $existing_package = find_stowed_path $target_subpath $link_dest
    if (-not $existing_pkg_path_from_cwd) {
        # The user is unstowing the package, so they don't want links to it.
        # Therefore we should allow them to have a link pointing elsewhere
        # which would conflict with the package if they were stowing it.
        debug 5 3 "Ignoring unowned link $target_subpath => $link_dest"
        return
    }

    $pkg_path_from_cwd = join_paths $Self.stow_path $package $pkg_subpath

    # Does the existing $target_subpath actually point to anything?
    if (filetest_e $existing_pkg_path_from_cwd) {
        if ($existing_pkg_path_from_cwd -ceq $pkg_path_from_cwd) {
            # It points to the package we're unstowing, so unstow the link.
            do_unlink $target_subpath
        }
        else {
            debug 5 3 "Ignoring link $target_subpath => $link_dest"
        }
    }
    else {
        debug 2 0 "--- removing invalid link into a stow directory: $pkg_path_from_cwd"
        do_unlink $target_subpath
    }
}

function link_owned_by_package([string]$target_subpath, [string]$link_dest) {
    $pkg_path_from_cwd, $stow_path, $package = find_stowed_path $target_subpath $link_dest
    $package
}

function find_stowed_path([string]$target_subpath, [string]$link_dest) {
    if (Test-AbsPath $link_dest) {
        # Symlink points to an absolute path, therefore it cannot be
        # owned by Stow.
        return '', '', ''
    }

    # Evaluate softlink relative to its target, without relying on
    # what's actually on the filesystem, since the link might not
    # exist yet.
    debug 4 2 "find_stowed_path(target=$target_subpath; source=$link_dest)"
    $pkg_path_from_cwd = join_paths (parent $target_subpath) $link_dest
    debug 4 3 "is symlink destination $pkg_path_from_cwd owned by stow?"

    # First check whether the link is owned by the current stow
    # directory, in which case $pkg_path_from_cwd will be a prefix of
    # $self->{stow_path}.
    $package, $pkg_subpath = link_dest_within_stow_dir $pkg_path_from_cwd
    if ($package.Length) {
        debug 4 3 "yes - package $package in $($Self.stow_path) may contain $pkg_subpath"
        return $pkg_path_from_cwd, $Self.stow_path, $package
    }

    # If no .stow file was found, we need to find out whether it's
    # owned by the current stow directory, in which case
    # $pkg_path_from_cwd will be a prefix of $self->{stow_path}.
    $stow_path, $ext_package = find_containing_marked_stow_dir $pkg_path_from_cwd
    if ($stow_path.Length) {
        debug 5 5 "yes - $stow_path in $pkg_path_from_cwd was marked as a stow dir; package=$ext_package"
        return $pkg_path_from_cwd, $stow_path, $ext_package
    }

    return '', '', ''
}

function link_dest_within_stow_dir([string]$link_dest) {
    debug 4 4 "common prefix? link_dest=$link_dest; stow_path=$($Self.stow_path)"

    $prefix = "$($Self.stow_path)/"
    if (-not $link_dest.StartsWith($prefix, [StringComparison]::Ordinal)) {
        debug 4 3 "no - $link_dest not under $($Self.stow_path)"
        return '', ''
    }
    $link_dest = $link_dest.Substring($prefix.Length)

    debug 4 4 "remaining after removing $($Self.stow_path): $link_dest"
    $dirs = $link_dest.Split('/')
    $package = $dirs[0]
    $pkg_subpath = canonpath (($dirs | Select-Object -Skip 1) -join '/')
    return $package, $pkg_subpath
}

function find_containing_marked_stow_dir([string]$pkg_path_from_cwd) {
    # Search for .stow files - this is a lot more expensive than
    # checking whether the link is owned by the current stow
    # directory, so we do it second.
    $segments = $pkg_path_from_cwd.Split('/')

    for ($last_segment = 0; $last_segment -lt $segments.Count; $last_segment++) {
        $parts = @($segments[0..$last_segment])
        $path = join_paths @parts
        debug 5 5 "is $path marked stow dir?"
        if (marked_stow_dir $path) {
            if ($last_segment -eq $segments.Count - 1) {
                # This should be impossible since we're outside the stow dir
                internal_error 'find_stowed_path() called directly on stow dir'
            }
            return $path, $segments[$last_segment + 1]
        }
    }
    return '', ''
}

function cleanup_invalid_links([string]$dir) {
    $cwd = getcwd
    debug 2 0 "Cleaning up any invalid links in $dir (pwd=$cwd)"

    if (-not (filetest_d $dir)) {
        internal_error "cleanup_invalid_links() called with a non-directory: $dir"
    }

    $listing = perl_readdir $dir
    if ($null -eq $listing) { error "cannot read directory: $dir ($Errno)" }

    foreach ($node in $listing) {
        $node_path = join_paths $dir $node

        if (-not (filetest_l $node_path)) { continue }

        debug 4 1 "Checking validity of link $node_path"

        if ($Self.link_task_for.ContainsKey($node_path)) {
            $action = $Self.link_task_for[$node_path].action
            if ($action -cne 'remove') {
                warn "Unexpected action $action scheduled for $node_path; skipping clean-up"
            }
            else {
                debug 4 2 "$node_path scheduled for removal; skipping clean-up"
            }
            continue
        }

        # Where is the link pointing?
        # (don't use read_a_link() here)
        $link_dest = perl_readlink $node_path
        if (-not $link_dest) {
            error "Could not read link $node_path"
        }

        $target_subpath = join_paths $dir $link_dest
        debug 4 2 "join $dir $link_dest"
        if (filetest_e $target_subpath) {
            debug 4 2 "Link target $link_dest exists at $target_subpath; skipping clean up"
            continue
        }
        else {
            debug 4 2 "Link target $link_dest doesn't exist at $target_subpath"
        }

        debug 3 1 ("Checking whether valid link $node_path -> $link_dest is " +
                   'owned by stow')

        $owner = link_owned_by_package $node_path $link_dest
        if ($owner) {
            # owned by stow
            debug 2 0 ("--- removing link owned by ${owner}: $node_path => " +
                       (join_paths $dir $link_dest))
            do_unlink $node_path
        }
    }
}

function foldable([string]$target_subdir) {
    debug 3 2 "Is $target_subdir foldable?"
    if ($Self['no-folding']) {
        debug 3 3 'Not foldable because --no-folding enabled'
        return ''
    }

    $listing = perl_readdir $target_subdir
    if ($null -eq $listing) { error "Cannot read directory `"$target_subdir`" ($Errno)`n" }

    # We want to see if all the symlinks in $target_subdir point to
    # files under the same parent subdirectory in the package
    # (e.g. ../../stow/pkg1/common_dir/file1).  So remember which
    # parent subdirectory we've already seen, and if we come across a
    # second one which is different,
    # (e.g. ../../stow/pkg2/common_dir/file2), then $target_subdir
    # common_dir which contains file{1,2} cannot be folded to be
    # a symlink to (say) ../../stow/pkg1/common_dir.
    $parent_in_pkg = ''

    foreach ($node in $listing) {
        $target_node_path = join_paths $target_subdir $node

        # Skip nodes scheduled for removal
        if (-not (is_a_node $target_node_path)) { continue }

        # If it's not a link then we can't fold its parent
        if (-not (is_a_link $target_node_path)) {
            debug 3 3 "Not foldable because $target_node_path not a link"
            return ''
        }

        # Where is the link pointing?
        $link_dest = read_a_link $target_node_path
        if (-not $link_dest) {
            error "Could not read link $target_node_path"
        }
        $new_parent = parent $link_dest
        if ($parent_in_pkg -ceq '') {
            $parent_in_pkg = $new_parent
        }
        elseif ($parent_in_pkg -cne $new_parent) {
            debug 3 3 "Not foldable because $target_subdir contains links to entries in both $parent_in_pkg and $new_parent"
            return ''
        }
    }
    if (-not $parent_in_pkg) {
        debug 3 3 "Not foldable because $target_subdir contains no links"
        return ''
    }

    # If we get here then all nodes inside $target_subdir are links,
    # and those links point to nodes inside the same directory.

    # chop of leading '..' to get the path to the common parent directory
    # relative to the parent of our $target_subdir
    $parent_in_pkg = $parent_in_pkg -creplace '\A\.\./', ''

    # If the resulting path is owned by stow, we can fold it
    if (link_owned_by_package $target_subdir $parent_in_pkg) {
        debug 3 3 "$target_subdir is foldable"
        return $parent_in_pkg
    }
    else {
        debug 3 3 "$target_subdir is not foldable"
        return ''
    }
}

function fold_tree([string]$target_subdir, [string]$pkg_subpath) {
    debug 3 0 "--- Folding tree: $target_subdir => $pkg_subpath"

    $listing = perl_readdir $target_subdir
    if ($null -eq $listing) { error "Cannot read directory `"$target_subdir`" ($Errno)`n" }

    foreach ($node in $listing) {
        if (-not (is_a_node (join_paths $target_subdir $node))) { continue }
        do_unlink (join_paths $target_subdir $node)
    }
    do_rmdir $target_subdir
    do_link $pkg_subpath $target_subdir
}

function conflict([string]$action, [string]$package, [string]$message) {
    debug 2 0 "CONFLICT when ${action}ing ${package}: $message"
    if (-not $Self.conflicts.ContainsKey($action)) {
        $Self.conflicts[$action] = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)
    }
    $by_package = $Self.conflicts[$action]
    if (-not $by_package.ContainsKey($package)) {
        $by_package[$package] = [Collections.Generic.List[string]]::new()
    }
    $by_package[$package].Add($message)
    $Self.conflict_count++
}

function get_conflicts { , $Self.conflicts }

function get_conflict_count { $Self.conflict_count }

function get_tasks { , $Self.tasks }

function get_action_count { $Self.action_count }

function ignore([string]$stow_path, [string]$package, [string]$target) {
    if (-not $target.Length) { internal_error 'Stow::ignore() called with empty target' }

    foreach ($suffix in $Self.ignore) {
        if ($suffix.IsMatch($target)) {
            debug 4 1 "Ignoring path $target due to --ignore=$(Format-Qr $suffix)"
            return 1
        }
    }

    $package_dir = join_paths $stow_path $package
    $regexps = get_ignore_regexps $package_dir
    $path_regexp = $regexps[0]
    $segment_regexp = $regexps[1]
    debug 5 2 ('Ignore list regexp for paths:    ' + $(if ($null -ne $path_regexp) { "/$(Format-Qr $path_regexp)/" } else { 'none' }))
    debug 5 2 ('Ignore list regexp for segments: ' + $(if ($null -ne $segment_regexp) { "/$(Format-Qr $segment_regexp)/" } else { 'none' }))

    if ($null -ne $path_regexp -and $path_regexp.IsMatch("/$target")) {
        debug 4 1 "Ignoring path /$target"
        return 1
    }

    $basename = $target -creplace '.+/', ''
    if ($null -ne $segment_regexp -and $segment_regexp.IsMatch($basename)) {
        debug 4 1 "Ignoring path segment $basename"
        return 1
    }

    debug 5 1 "Not ignoring $target"
    return 0
}

function get_ignore_regexps([string]$dir) {
    # N.B. the local and global stow ignore files have to have different
    # names so that:
    #   1. the global one can be a symlink to within a stow
    #      package, managed by stow itself, and
    #   2. the local ones can be ignored via hardcoded logic in
    #      GlobsToRegexp(), so that they always stay within their stow packages.

    $local_stow_ignore = join_paths $dir $LOCAL_IGNORE_FILE
    $global_stow_ignore = join_paths $HomeDir $GLOBAL_IGNORE_FILE

    foreach ($file in $local_stow_ignore, $global_stow_ignore) {
        if (filetest_e $file) {
            debug 5 1 "Using ignore file: $file"
            return get_ignore_regexps_from_file $file
        }
        else {
            debug 5 1 "$file didn't exist"
        }
    }

    debug 4 1 'Using built-in ignore list'
    return , $default_global_ignore_regexps
}

$ignore_file_regexps = [Collections.Generic.Dictionary[string, object]]::new([StringComparer]::Ordinal)

function get_ignore_regexps_from_file([string]$file) {
    if ($ignore_file_regexps.ContainsKey($file)) {
        debug 4 2 "Using memoized regexps from $file"
        return , $ignore_file_regexps[$file]
    }

    try { $lines = [IO.File]::ReadAllLines((Get-FsPath $file)) }
    catch {
        debug 4 2 "Failed to open ${file}: $(Get-Errno $_)"
        return , @($null, $null)
    }

    $regexps = get_ignore_regexps_from_fh $lines
    $ignore_file_regexps[$file] = $regexps
    return , $regexps
}

function get_ignore_regexps_from_fh([string[]]$lines) {
    $regexps = [Collections.Generic.List[string]]::new()
    foreach ($line in $lines) {
        $line = $line -creplace '^\s+', '' -creplace '\s+$', ''
        if ($line -cmatch '^#' -or $line.Length -eq 0) { continue }
        $line = $line -creplace '\s+#.+', ''   # strip comments to right of pattern
        $line = $line -creplace '\\#', '#'
        if (-not $regexps.Contains($line)) { $regexps.Add($line) }
    }

    # Local ignore lists should *always* stay within the stow directory,
    # because this is the only place stow looks for them.
    $local = '^/' + (quotemeta $LOCAL_IGNORE_FILE) + '$'
    if (-not $regexps.Contains($local)) { $regexps.Add($local) }

    return compile_ignore_regexps $regexps
}

function compile_ignore_regexps($regexps) {
    $segment_regexps = [Collections.Generic.List[string]]::new()
    $path_regexps = [Collections.Generic.List[string]]::new()
    foreach ($regexp in $regexps) {
        if ($regexp.IndexOf('/') -lt 0) {
            # No / found in regexp, so use it for matching against basename
            $segment_regexps.Add($regexp)
        }
        else {
            # / found in regexp, so use it for matching against full path
            $path_regexps.Add($regexp)
        }
    }

    $segment_regexp = $null
    $path_regexp = $null
    if ($segment_regexps.Count) { $segment_regexp = compile_regexp ('^(' + ($segment_regexps -join '|') + ')$') }
    if ($path_regexps.Count) { $path_regexp = compile_regexp ('(^|/)(' + ($path_regexps -join '|') + ')(/|$)') }

    return , @($path_regexp, $segment_regexp)
}

function compile_regexp([string]$regexp) {
    try { [regex]::new($regexp) }
    catch { die "Failed to compile regexp: $(Get-Errno $_)`n" }
}

function defer([string]$path) {
    foreach ($prefix in $Self.defer) {
        if ($prefix.IsMatch($path)) { return 1 }
    }
    return 0
}

function override([string]$path) {
    foreach ($regex in $Self.override) {
        if ($regex.IsMatch($path)) { return 1 }
    }
    return 0
}

function process_tasks {
    debug 2 0 'Processing tasks...'

    # Strip out all tasks with a skip action
    $Self.tasks = [Collections.Generic.List[object]]@($Self.tasks | Where-Object { $_.action -cne 'skip' })

    if ($Self.tasks.Count -eq 0) { return }

    within_target_do {
        foreach ($task in $Self.tasks) {
            process_task $task
        }
    }

    debug 2 0 'Processing tasks... done'
}

function process_task($task) {
    if ($task.action -ceq 'create') {
        if ($task.type -ceq 'dir') {
            if (-not (perl_mkdir $task.path)) { error "Could not create directory: $($task.path) ($Errno)" }
            return
        }
        elseif ($task.type -ceq 'link') {
            if (-not (perl_symlink $task.source $task.path)) {
                error "Could not create symlink: $($task.path) => $($task.source) ($Errno)"
            }
            return
        }
    }
    elseif ($task.action -ceq 'remove') {
        if ($task.type -ceq 'dir') {
            if (-not (perl_rmdir $task.path)) { error "Could not remove directory: $($task.path) ($Errno)" }
            return
        }
        elseif ($task.type -ceq 'link') {
            if (-not (perl_unlink $task.path)) { error "Could not remove link: $($task.path) ($Errno)" }
            return
        }
    }
    elseif ($task.action -ceq 'move') {
        if ($task.type -ceq 'file') {
            # rename() not good enough, since the stow directory
            # might be on a different filesystem to the target.
            if (-not (perl_move $task.path $task.dest)) { error "Could not move $($task.path) -> $($task.dest) ($Errno)" }
            return
        }
    }

    # Should never happen.
    internal_error "bad task action: $($task.action)"
}

function link_task_action([string]$path) {
    if (-not $Self.link_task_for.ContainsKey($path)) {
        debug 4 4 "| link_task_action($path): no task"
        return ''
    }

    $action = $Self.link_task_for[$path].action
    if ($action -cne 'remove' -and $action -cne 'create') { internal_error "bad task action: $action" }

    debug 4 1 "link_task_action($path): link task exists with action $action"
    return $action
}

function dir_task_action([string]$path) {
    if (-not $Self.dir_task_for.ContainsKey($path)) {
        debug 4 4 "| dir_task_action($path): no task"
        return ''
    }

    $action = $Self.dir_task_for[$path].action
    if ($action -cne 'remove' -and $action -cne 'create') { internal_error "bad task action: $action" }

    debug 4 4 "| dir_task_action($path): dir task exists with action $action"
    return $action
}

function parent_link_scheduled_for_removal([string]$target_path) {
    $prefix = ''
    foreach ($part in [regex]::Split($target_path, '/+')) {
        $prefix = join_paths $prefix $part
        debug 5 4 "| parent_link_scheduled_for_removal($target_path): prefix $prefix"
        if ($Self.link_task_for.ContainsKey($prefix) -and
            $Self.link_task_for[$prefix].action -ceq 'remove') {
            debug 4 4 "| parent_link_scheduled_for_removal($target_path): link scheduled for removal"
            return 1
        }
    }

    debug 4 4 "| parent_link_scheduled_for_removal($target_path): returning false"
    return 0
}

function is_a_link([string]$target_path) {
    debug 4 2 "is_a_link($target_path)"

    $action = link_task_action $target_path
    if ($action) {
        if ($action -ceq 'remove') {
            debug 4 2 "is_a_link($target_path): returning 0 (remove action found)"
            return 0
        }
        elseif ($action -ceq 'create') {
            debug 4 2 "is_a_link($target_path): returning 1 (create action found)"
            return 1
        }
    }

    if (filetest_l $target_path) {
        # Check if any of its parent are links scheduled for removal
        # (need this for edge case during unfolding)
        debug 4 2 "is_a_link($target_path): is a real link"
        if (parent_link_scheduled_for_removal $target_path) { return 0 } else { return 1 }
    }

    debug 4 2 "is_a_link($target_path): returning 0"
    return 0
}

function is_a_dir([string]$target_path) {
    debug 4 1 "is_a_dir($target_path)"
    $action = dir_task_action $target_path
    if ($action) {
        if ($action -ceq 'remove') {
            return 0
        }
        elseif ($action -ceq 'create') {
            return 1
        }
    }

    if (parent_link_scheduled_for_removal $target_path) { return 0 }

    if (filetest_d $target_path) {
        debug 4 1 "is_a_dir($target_path): real dir"
        return 1
    }

    debug 4 1 "is_a_dir($target_path): returning false"
    return 0
}

function is_a_node([string]$target_path) {
    debug 4 4 "| Checking whether $target_path is a current/planned node"

    $laction = link_task_action $target_path
    $daction = dir_task_action $target_path

    if ($laction -ceq 'remove') {
        if ($daction -ceq 'remove') {
            internal_error "removing link and dir: $target_path"
            return 0
        }
        elseif ($daction -ceq 'create') {
            # Assume that we're unfolding $target_path, and that the link
            # removal action is earlier than the dir creation action
            # in the task queue.  FIXME: is this a safe assumption?
            return 1
        }
        else { # no dir action
            return 0
        }
    }
    elseif ($laction -ceq 'create') {
        if ($daction -ceq 'remove') {
            # Assume that we're folding $target_path, and that the dir
            # removal action is earlier than the link creation action
            # in the task queue.  FIXME: is this a safe assumption?
            return 1
        }
        elseif ($daction -ceq 'create') {
            internal_error "creating link and dir: $target_path"
            return 1
        }
        else { # no dir action
            return 1
        }
    }
    else {
        # No link action
        if ($daction -ceq 'remove') {
            return 0
        }
        elseif ($daction -ceq 'create') {
            return 1
        }
        else { # no dir action
            # fall through to below
        }
    }

    if (parent_link_scheduled_for_removal $target_path) { return 0 }

    if (filetest_e $target_path) {
        debug 4 3 "| is_a_node($target_path): really exists"
        return 1
    }

    debug 4 3 "| is_a_node($target_path): returning false"
    return 0
}

function read_a_link([string]$link) {
    $action = link_task_action $link
    if ($action) {
        debug 4 2 "read_a_link(${link}): task exists with action $action"

        if ($action -ceq 'create') {
            return $Self.link_task_for[$link].source
        }
        elseif ($action -ceq 'remove') {
            internal_error "read_a_link() passed a path that is scheduled for removal: $link"
        }
    }
    elseif (filetest_l $link) {
        debug 4 2 "read_a_link(${link}): is a real link"
        $link_dest = perl_readlink $link
        if (-not $link_dest) { error "Could not read link: $link ($Errno)" }
        return $link_dest
    }
    internal_error "read_a_link() passed a non-link path: $link`n"
}

function do_link([string]$link_dest, [string]$link_src) {
    if ($Self.dir_task_for.ContainsKey($link_src)) {
        $task_ref = $Self.dir_task_for[$link_src]

        if ($task_ref.action -ceq 'create') {
            if ($task_ref.type -ceq 'dir') {
                internal_error "new link ($link_src => $link_dest) clashes with planned new directory"
            }
        }
        elseif ($task_ref.action -ceq 'remove') {
            # We may need to remove a directory before creating a link so continue.
        }
        else {
            internal_error "bad task action: $($task_ref.action)"
        }
    }

    if ($Self.link_task_for.ContainsKey($link_src)) {
        $task_ref = $Self.link_task_for[$link_src]

        if ($task_ref.action -ceq 'create') {
            if ($task_ref.source -cne $link_dest) {
                internal_error "new link clashes with planned new link: $($task_ref.path) => $($task_ref.source)"
            }
            else {
                debug 1 0 "LINK: $link_src => $link_dest (duplicates previous action)"
                return
            }
        }
        elseif ($task_ref.action -ceq 'remove') {
            if ($task_ref.source -ceq $link_dest) {
                # No need to remove a link we are going to recreate
                debug 1 0 "LINK: $link_src => $link_dest (reverts previous action)"
                $task_ref.action = 'skip'
                $null = $Self.link_task_for.Remove($link_src)
                return
            }
            # We may need to remove a link to replace it so continue
        }
        else {
            internal_error "bad task action: $($task_ref.action)"
        }
    }

    # Creating a new link
    debug 1 0 "LINK: $link_src => $link_dest"
    $task = @{
        action = 'create'
        type   = 'link'
        path   = $link_src
        source = $link_dest
    }
    $Self.tasks.Add($task)
    $Self.link_task_for[$link_src] = $task
}

function do_unlink([string]$file) {
    if ($Self.link_task_for.ContainsKey($file)) {
        $task_ref = $Self.link_task_for[$file]
        if ($task_ref.action -ceq 'remove') {
            debug 1 0 "UNLINK: $file (duplicates previous action)"
            return
        }
        elseif ($task_ref.action -ceq 'create') {
            # Unlinking a file we are going to create is a no-op
            debug 1 0 "UNLINK: $file (reverts previous action)"
            $task_ref.action = 'skip'
            $null = $Self.link_task_for.Remove($file)
            return
        }
        else {
            internal_error "bad task action: $($task_ref.action)"
        }
    }

    # Stow.pm also checks for a planned new directory here, but compares the
    # task itself (a hash reference) with 'create', which is never true.

    # Remove the link
    debug 1 0 "UNLINK: $file"

    $source = perl_readlink $file
    if (-not $source) { error "could not readlink $file ($Errno)" }

    $task = @{
        action = 'remove'
        type   = 'link'
        path   = $file
        source = $source
    }
    $Self.tasks.Add($task)
    $Self.link_task_for[$file] = $task
}

function do_mkdir([string]$dir) {
    if ($Self.link_task_for.ContainsKey($dir)) {
        $task_ref = $Self.link_task_for[$dir]

        if ($task_ref.action -ceq 'create') {
            internal_error "new dir clashes with planned new link ($($task_ref.path) => $($task_ref.source))"
        }
        elseif ($task_ref.action -ceq 'remove') {
            # May need to remove a link before creating a directory so continue
        }
        else {
            internal_error "bad task action: $($task_ref.action)"
        }
    }

    if ($Self.dir_task_for.ContainsKey($dir)) {
        $task_ref = $Self.dir_task_for[$dir]

        if ($task_ref.action -ceq 'create') {
            debug 1 0 "MKDIR: $dir (duplicates previous action)"
            return
        }
        elseif ($task_ref.action -ceq 'remove') {
            debug 1 0 "MKDIR: $dir (reverts previous action)"
            $task_ref.action = 'skip'
            $null = $Self.dir_task_for.Remove($dir)
            return
        }
        else {
            internal_error "bad task action: $($task_ref.action)"
        }
    }

    debug 1 0 "MKDIR: $dir"
    $task = @{
        action = 'create'
        type   = 'dir'
        path   = $dir
        source = $null
    }
    $Self.tasks.Add($task)
    $Self.dir_task_for[$dir] = $task
}

function do_rmdir([string]$dir) {
    if ($Self.link_task_for.ContainsKey($dir)) {
        $task_ref = $Self.link_task_for[$dir]
        internal_error "rmdir clashes with planned operation: $($task_ref.action) link $($task_ref.path) => $($task_ref.source)"
    }

    if ($Self.dir_task_for.ContainsKey($dir)) {
        # Stow.pm looks the task up in link_task_for here, where there is
        # none (see above), so it always ends with "bad task action".
        internal_error 'bad task action: '
    }

    debug 1 0 "RMDIR $dir"
    $task = @{
        action = 'remove'
        type   = 'dir'
        path   = $dir
        source = ''
    }
    $Self.tasks.Add($task)
    $Self.dir_task_for[$dir] = $task
}

function do_mv([string]$src, [string]$dst) {
    if ($Self.link_task_for.ContainsKey($src)) {
        # I don't *think* this should ever happen, but I'm not
        # 100% sure.
        $task_ref = $Self.link_task_for[$src]
        internal_error "do_mv: pre-existing link task for $src; action: $($task_ref.action), source: $($task_ref.source)"
    }
    elseif ($Self.dir_task_for.ContainsKey($src)) {
        $task_ref = $Self.dir_task_for[$src]
        internal_error "do_mv: pre-existing dir task for ${src}?! action: $($task_ref.action)"
    }

    # Remove the link
    debug 1 0 "MV: $src -> $dst"

    $task = @{
        action = 'move'
        type   = 'file'
        path   = $src
        dest   = $dst
    }
    $Self.tasks.Add($task)
}

function internal_error([string]$err_msg) {
    $trace = (Get-PSCallStack | Select-Object -Skip 1 | ForEach-Object { " at $($_.FunctionName) line $($_.ScriptLineNumber)" }) -join "`n"
    die "stow: INTERNAL ERROR: $err_msg`n$trace`nThis _is_ a bug.`n"
}

# Stow.pm's __DATA__: the default global ignore list (default-ignore-list)
$DefaultIgnoreList = @'
# Comments and blank lines are allowed.

RCS
.+,v

CVS
\.\#.+       # CVS conflict files / emacs lock files
\.cvsignore

\.svn
_darcs
\.hg

\.git
\.gitignore
\.gitmodules

.+~          # emacs backup files
\#.*\#       # emacs autosave files

^/README.*
^/LICENSE.*
^/COPYING
'@ -split '\r?\n'

$default_global_ignore_regexps = get_ignore_regexps_from_fh $DefaultIgnoreList


# ===== bin/stow =============================================================

function main([string[]]$argv) {
    $parsed = process_options $argv
    $options = $parsed.options

    new_Stow $options

    plan_unstow $parsed.unstow
    plan_stow $parsed.stow

    $conflicts = get_conflicts
    if ($conflicts.Count) {
        foreach ($action in 'unstow', 'stow') {
            if (-not $conflicts.ContainsKey($action)) { continue }
            foreach ($package in (Sort-Ordinal $conflicts[$action].Keys)) {
                warn "WARNING! ${action}ing $package would cause conflicts:"
                foreach ($message in (Sort-Ordinal $conflicts[$action][$package])) {
                    warn "  * $message"
                }
            }
        }
        warn 'All operations aborted.'
        return 1
    }
    else {
        if ($options['simulate']) {
            warn 'WARNING: in simulation mode so not modifying filesystem.'
            return 0
        }

        process_tasks
    }
    return 0
}

function process_options([string[]]$argv) {
    # Get cli options.
    $cli = parse_options $argv

    # A POSIX shell expands ~ before stow sees it; PowerShell doesn't.
    foreach ($option in 'dir', 'target') {
        if ($cli.options.ContainsKey($option)) {
            $cli.options[$option] = $cli.options[$option] -creplace '^~(?=$|[/\\])', $HomeDir
        }
    }

    # Get the .stowrc options.
    # Note that rc_pkgs_to_unstow and rc_pkgs_to_stow are ignored.
    $rc = get_config_file_options

    # Merge .stowrc and command line options.
    # Preference is given to cli options.
    $options = $rc.options.Clone()
    foreach ($option in @($cli.options.Keys)) {
        $rc_value = $rc.options[$option]
        $cli_value = $cli.options[$option]
        if ($cli_value -is [Collections.IList] -and $null -ne $rc_value) {
            # rc options come first in merged arrays.
            $options[$option] = @($rc_value) + @($cli_value)
        }
        else {
            # cli options overwrite conflicting rc options.
            $options[$option] = $cli_value
        }
    }

    # Run checks on the merged options.
    sanitize_path_options $options
    check_packages $cli.unstow $cli.stow

    # Return merged and processed options.
    @{ options = $options; unstow = $cli.unstow; stow = $cli.stow }
}

# Getopt::Long with no_ignore_case, bundling and permute: after - every letter is
# an option, after -- a name or a unique abbreviation of one.
$OptionSpecs = @(
    @{ names = @('verbose', 'v'); arg = 'optint' }
    @{ names = @('help', 'h') }
    @{ names = @('simulate', 'n', 'no') }
    @{ names = @('version', 'V') }
    @{ names = @('compat', 'p') }
    @{ names = @('dir', 'd'); arg = 'string' }
    @{ names = @('target', 't'); arg = 'string' }
    @{ names = @('adopt') }
    @{ names = @('no-folding') }
    @{ names = @('dotfiles') }
    # clean and pre-compile any regex's at parse time
    @{ names = @('ignore'); arg = 'string'; regex = @('(', ')\z') }
    @{ names = @('override'); arg = 'string'; regex = @('\A(', ')') }
    @{ names = @('defer'); arg = 'string'; regex = @('\A(', ')') }
    # a little craziness so we can do different actions on the same line:
    # a -D, -S, or -R changes the action that will be performed on the
    # package arguments that follow it.
    @{ names = @('D', 'delete'); action = 'unstow' }
    @{ names = @('S', 'stow'); action = 'stow' }
    @{ names = @('R', 'restow'); action = 'restow' }
)

function Find-Option([string]$name, [bool]$long) {
    # Getopt::Long::FindOption: @{ spec; name } or $null after a warning
    foreach ($spec in $OptionSpecs) {
        foreach ($n in $spec.names) {
            if (($long -or $n.Length -eq 1) -and $n -ceq $name) { return @{ spec = $spec; name = $n } }
        }
    }
    if (-not $long) {
        warn "Unknown option: $name"
        return $null
    }

    $hits = [Collections.Generic.List[string]]::new()
    $specs = [Collections.Generic.List[object]]::new()
    foreach ($spec in $OptionSpecs) {
        $hit = $false
        foreach ($n in $spec.names) {
            if ($n.StartsWith($name, [StringComparison]::Ordinal)) { $hits.Add($n); $hit = $true }
        }
        if ($hit) { $specs.Add($spec) }
    }
    if ($specs.Count -eq 1) {
        return @{ spec = $specs[0]; name = $(if ($hits.Count -eq 1) { $hits[0] } else { $specs[0].names[0] }) }
    }
    if ($specs.Count -gt 1) {
        warn "Option $name is ambiguous ($((Sort-Ordinal $hits) -join ', '))"
    }
    else {
        warn "Unknown option: $name"
    }
    return $null
}

function Set-Option([hashtable]$state, [hashtable]$options, [hashtable]$spec, $value) {
    $key = $spec.names[0]
    if ($spec['action']) {
        $state.action = $spec['action']
    }
    elseif ($spec['regex']) {
        try { $regex = [regex]::new($spec['regex'][0] + $value + $spec['regex'][1]) }
        catch { warn (Get-Errno $_); $state.errors++; return }
        if (-not $options.ContainsKey($key)) { $options[$key] = [Collections.Generic.List[object]]::new() }
        $options[$key].Add($regex)
    }
    elseif ($spec['arg'] -ceq 'string') {
        $options[$key] = $value
    }
    elseif ($spec['arg'] -ceq 'optint') {
        if ($null -ne $value) { $options[$key] = [int]($value -replace '_', '') }
        else { $options[$key] = [int]$options[$key] + 1 }
    }
    else {
        $options[$key] = 1
    }
}

function parse_options([string[]]$argv) {
    $options = @{}
    $pkgs_to_unstow = [Collections.Generic.List[string]]::new()
    $pkgs_to_stow = [Collections.Generic.List[string]]::new()
    $state = @{ action = 'stow'; errors = 0 }
    $int = '^[-+]?_*[0-9][0-9_]*$'

    $i = 0
    while ($i -lt $argv.Count) {
        $arg = $argv[$i++]
        if ($arg -ceq '--') { break }

        if ($arg.StartsWith('--')) {
            $name = $arg.Substring(2)
            $value = $null
            $eq = $name.IndexOf('=', [Math]::Min(1, $name.Length))
            if ($eq -gt 0) { $value = $name.Substring($eq + 1); $name = $name.Substring(0, $eq) }
            $found = Find-Option $name $true
            if (-not $found) { $state.errors++; continue }
            $spec = $found.spec
            $name = $found.name
            if ($spec['arg'] -ceq 'string') {
                if ($(if ($null -ne $value) { $value -ceq '' } else { $i -ge $argv.Count })) {
                    warn "Option $name requires an argument"
                    $state.errors++
                    continue
                }
                if ($null -eq $value) { $value = $argv[$i++] }
            }
            elseif ($spec['arg'] -ceq 'optint') {
                if ($value -ceq '') { $value = $null }
                if ($null -ne $value -and $value -cnotmatch $int) {
                    warn "Value `"$value`" invalid for option $name (integer number expected)"
                    $state.errors++
                    continue
                }
                if ($null -eq $value -and $i -lt $argv.Count -and $argv[$i] -cmatch $int) { $value = $argv[$i++] }
            }
            elseif ($null -ne $value) {
                warn "Option $name does not take an argument"
                $state.errors++
                continue
            }
            Set-Option $state $options $spec $value
        }
        elseif ($arg.Length -gt 1 -and $arg.StartsWith('-')) {
            $j = 1
            while ($j -lt $arg.Length) {
                $name = $arg[$j++].ToString()
                $found = Find-Option $name $false
                if (-not $found) { $state.errors++; continue }
                $spec = $found.spec
                $value = $null
                $rest = $arg.Substring($j)
                if ($spec['arg'] -ceq 'string') {
                    $j = $arg.Length
                    if ($rest.Length) { $value = $rest }
                    elseif ($i -lt $argv.Count) { $value = $argv[$i++] }
                    else { warn "Option $name requires an argument"; $state.errors++; continue }
                }
                elseif ($spec['arg'] -ceq 'optint') {
                    $m = [regex]::Match($rest, '^[-+]?_*[0-9][0-9_]*')
                    if ($m.Success) { $value = $m.Value; $j += $m.Length }
                    elseif (-not $rest.Length -and $i -lt $argv.Count -and $argv[$i] -cmatch $int) { $value = $argv[$i++] }
                }
                Set-Option $state $options $spec $value
            }
        }
        else {
            # Handler for non-option arguments
            if ($state.action -ceq 'restow') {
                $pkgs_to_unstow.Add($arg)
                $pkgs_to_stow.Add($arg)
            }
            elseif ($state.action -ceq 'unstow') {
                $pkgs_to_unstow.Add($arg)
            }
            else {
                $pkgs_to_stow.Add($arg)
            }
        }
    }

    if ($state.errors) { usage '' }
    if ($options['help']) { usage }
    if ($options['version']) { version }

    @{ options = $options; unstow = $pkgs_to_unstow; stow = $pkgs_to_stow }
}

function sanitize_path_options([hashtable]$options) {
    if (-not $options.ContainsKey('dir')) {
        $options.dir = $(if ($env:STOW_DIR) { $env:STOW_DIR } else { getcwd })
    }

    if (-not (filetest_d $options.dir)) {
        usage "--dir value '$($options.dir)' is not a valid directory"
    }

    if ($options.ContainsKey('target')) {
        if (-not (filetest_d $options.target)) {
            usage "--target value '$($options.target)' is not a valid directory"
        }
    }
    else {
        $parent = parent ($options.dir -replace '\\', '/')
        $options.target = $(if ($parent) { $parent } else { '.' })
    }
}

function check_packages($pkgs_to_stow, $pkgs_to_unstow) {
    if ($pkgs_to_stow.Count -eq 0 -and $pkgs_to_unstow.Count -eq 0) {
        usage 'No packages to stow or unstow'
    }

    # check package arguments
    foreach ($list in $pkgs_to_stow, $pkgs_to_unstow) {
        for ($i = 0; $i -lt $list.Count; $i++) {
            $list[$i] = $list[$i] -replace '[/\\]+$', ''    # delete trailing slashes
            if ($list[$i] -match '[/\\]') {
                error 'Slashes are not permitted in package names'
            }
        }
    }
}

function get_config_file_options {
    $defaults = [Collections.Generic.List[string]]::new()
    $dirlist = [Collections.Generic.List[string]]::new()
    $dirlist.Add('.stowrc')
    if ($HomeDir) {
        $dirlist.Insert(0, "$HomeDir/.stowrc")
    }
    foreach ($file in $dirlist) {
        if (filetest_r $file) {
            try { $lines = [IO.File]::ReadAllLines((Get-FsPath $file)) }
            catch { Set-ErrnoFrom $_; die "Could not open $file for reading`n" }
            foreach ($line in $lines) {
                foreach ($word in (shellwords $line)) { $defaults.Add($word) }
            }
        }
    }

    # Parse the options
    $rc = parse_options $defaults.ToArray()

    # Expand environment variables and glob characters.
    if ($rc.options.ContainsKey('target')) {
        $rc.options.target = expand_filepath $rc.options.target '--target option'
    }
    if ($rc.options.ContainsKey('dir')) {
        $rc.options.dir = expand_filepath $rc.options.dir '--dir option'
    }

    $rc
}

function expand_filepath([string]$path, [string]$source) {
    $path = expand_environment $path $source
    $path = expand_tilde $path
    $path
}

function expand_environment([string]$path, [string]$source) {
    # Replace non-escaped $VAR and ${VAR} with $ENV{VAR}
    foreach ($pattern in '(?<!\\)\$\{((?:\w|\s)+)\}', '(?<!\\)\$(\w+)') {
        $expanded = [Text.StringBuilder]::new()
        $pos = 0
        foreach ($m in [regex]::Matches($path, $pattern)) {
            $null = $expanded.Append($path, $pos, $m.Index - $pos)
            $null = $expanded.Append((_safe_expand_env_var $m.Groups[1].Value $source))
            $pos = $m.Index + $m.Length
        }
        $null = $expanded.Append($path, $pos, $path.Length - $pos)
        $path = $expanded.ToString()
    }

    # Remove \$ escapes.
    $path.Replace('\$', '$')
}

function _safe_expand_env_var([string]$var, [string]$source) {
    $value = [Environment]::GetEnvironmentVariable($var)
    if ($null -eq $value) {
        die "$source references undefined environment variable `$$var; aborting!`n"
    }
    $value
}

function expand_tilde([string]$path) {
    # Replace tilde with home path; ~user stays, Windows has no getpwnam().
    $m = [regex]::Match($path, '^~([^/\\]*)')
    if ($m.Success -and -not $m.Groups[1].Value) {
        $path = $HomeDir + $path.Substring(1)
    }

    # Replace espaced tilde with regular tilde.
    $path.Replace('\~', '~')
}

$ShellwordRegex = [regex]::new(@'
^(?:(")((?>[^\\"]*(?:\\.[^\\"]*)*))"|(')((?>[^\\']*(?:\\.[^\\']*)*))'|((?:\\.|[^\\"'])*?)(\z|\s+|(?!^)(?=["'])))
'@.Trim(), [Text.RegularExpressions.RegexOptions]::Singleline)

function shellwords([string]$line) {
    # Text::ParseWords::shellwords
    $line = $line -creplace '^\s+', ''
    $words = [Collections.Generic.List[object]]::new()
    $word = $null
    while ($line.Length) {
        $m = $ShellwordRegex.Match($line)
        if (-not $m.Success) { return , [string[]]@() }
        $line = $line.Substring($m.Length)
        $quote = $null
        $quoted = ''
        if ($m.Groups[1].Success) { $quote = '"'; $quoted = $m.Groups[2].Value }
        elseif ($m.Groups[3].Success) { $quote = "'"; $quoted = $m.Groups[4].Value }
        $unquoted = $m.Groups[5].Value
        $delim = $m.Groups[6].Value
        if ($null -eq $quote -and -not $unquoted.Length -and -not $delim.Length) { return , [string[]]@() }

        $unquoted = $unquoted -creplace '(?s)\\(.)', '$1'
        if ($quote -ceq '"') { $quoted = $quoted -creplace '(?s)\\(.)', '$1' }
        $word = "$word" + $(if ($null -ne $quote) { $quoted } else { $unquoted })

        if ($delim.Length) {
            $words.Add($word)
            $word = $null
        }
        if (-not $line.Length) {
            $words.Add($word)
        }
    }
    if ($words.Count -and $null -eq $words[$words.Count - 1]) { $words.RemoveAt($words.Count - 1) }
    , [string[]]$words.ToArray()
}

function usage($msg = $null) {
    if ($msg) {
        warn "${ProgramName}: $msg`n"
    }

    $script:Exit = @{
        code = $(if ($null -ne $msg) { 1 } else { 0 })
        out  = @"
$ProgramName (GNU Stow) version $VERSION

SYNOPSIS:

    $ProgramName [OPTION ...] [-D|-S|-R] PACKAGE ... [-D|-S|-R] PACKAGE ...

OPTIONS:

    -d DIR, --dir=DIR     Set stow dir to DIR (default is current dir)
    -t DIR, --target=DIR  Set target to DIR (default is parent of stow dir)

    -S, --stow            Stow the package names that follow this option
    -D, --delete          Unstow the package names that follow this option
    -R, --restow          Restow (like stow -D followed by stow -S)

    --ignore=REGEX        Ignore files ending in this Perl regex
    --defer=REGEX         Don't stow files beginning with this Perl regex
                          if the file is already stowed to another package
    --override=REGEX      Force stowing files beginning with this Perl regex
                          if the file is already stowed to another package
    --adopt               (Use with care!)  Import existing files into stow package
                          from target.  Please read docs before using.
    --dotfiles            Enables special handling for dotfiles that are
                          Stow packages that start with "dot-" and not "."
    -p, --compat          Use legacy algorithm for unstowing

    -n, --no, --simulate  Do not actually make any filesystem changes
    -v, --verbose[=N]     Increase verbosity (levels are from 0 to 5;
                            -v or --verbose adds 1; --verbose=N sets level)
    -V, --version         Show stow version number
    -h, --help            Show this help

Report bugs to: bug-stow@gnu.org
Stow home page: <http://www.gnu.org/software/stow/>
General help using GNU software: <http://www.gnu.org/gethelp/>
"@
    }
    throw 'exit'
}

function version {
    $script:Exit = @{ code = 0; out = "$ProgramName (GNU Stow) version $VERSION" }
    throw 'exit'
}


$Cwd = Get-PhysicalPath (Get-Location -PSProvider FileSystem).ProviderPath
try {
    $status = main ([string[]]@($args))
    exit $status
}
catch {
    if ($Exit) {
        if ($Exit.out) { $Exit.out -split '\r?\n' }
        exit $Exit.code
    }
    if ($null -ne $Died) {
        $StdErr.Write($Died)
        exit $(if ($ErrnoCode) { $ErrnoCode } else { 255 })
    }
    # a bug in this port, not a stow error
    $StdErr.WriteLine("${ProgramName}: $($_.Exception.Message)`n$($_.ScriptStackTrace)")
    exit 255
}
