#!/usr/bin/perl
# DuplicateFinder.command - find exact duplicate files in a folder on macOS.
# Double-click it: pick a folder, it scans recursively and opens an HTML
# report (full paths) plus a CSV, saved under ~/Desktop/DuplicateFinderReports.
# Uses only tools that ship with macOS (perl). Nothing is deleted or moved.
#
# Command-line use:
#   ./DuplicateFinder.command --folder PATH [--out DIR] [--no-open]
#                             [--min-size BYTES] [--include-hidden] [--include-empty]
use strict;
use warnings;
use Digest::SHA ();
use File::Find ();
use File::Path qw(make_path);
use File::Basename qw(basename);
use Cwd qw(abs_path);
use POSIX qw(strftime);

my %opt = (folder => undef, out => undef, open => 1,
           min_size => 0, include_hidden => 0, include_empty => 0);
while (@ARGV) {
    my $a = shift @ARGV;
    if    ($a eq '--folder')         { $opt{folder} = shift @ARGV }
    elsif ($a eq '--out')            { $opt{out} = shift @ARGV }
    elsif ($a eq '--min-size')       { $opt{min_size} = shift @ARGV }
    elsif ($a eq '--no-open')        { $opt{open} = 0 }
    elsif ($a eq '--include-hidden') { $opt{include_hidden} = 1 }
    elsif ($a eq '--include-empty')  { $opt{include_empty} = 1 }
    elsif ($a eq '--help' or $a eq '-h') {
        print "Usage: DuplicateFinder.command [--folder PATH] [--out DIR] [--no-open]\n",
              "                               [--min-size BYTES] [--include-hidden] [--include-empty]\n";
        exit 0;
    }
    else { die "Unknown option: $a (try --help)\n" }
}
my $interactive = !defined $opt{folder};

if ($interactive) {
    # Native macOS folder picker.
    my $picked = `osascript -e 'POSIX path of (choose folder with prompt "Select a folder to scan for duplicate files:")' 2>/dev/null`;
    chomp $picked;
    if (!$picked) { print "Cancelled.\n"; exit 0; }
    $opt{folder} = $picked;
}
my $root = abs_path($opt{folder});
die "Not a folder: $opt{folder}\n" unless defined $root && -d $root;

sub fmt_bytes {
    my ($n) = @_;
    return "$n B" if $n < 1024;
    my @u = qw(KB MB GB TB);
    my $i = -1;
    do { $n /= 1024; $i++ } while ($n >= 1024 && $i < $#u);
    return sprintf($n >= 100 ? "%.0f %s" : "%.1f %s", $n, $u[$i]);
}
sub esc {
    my ($s) = @_;
    $s =~ s/&/&amp;/g; $s =~ s/</&lt;/g; $s =~ s/>/&gt;/g; $s =~ s/"/&quot;/g;
    return $s;
}
sub csv_cell {
    my ($v) = @_;
    return $v =~ /[",\n]/ ? '"' . ($v =~ s/"/""/gr) . '"' : $v;
}

# --- collect files -----------------------------------------------------------
my @files;
my $errors = 0;
File::Find::find({
    no_chdir => 1,
    follow   => 0,
    wanted   => sub {
        my $path = $File::Find::name;
        my $rel  = substr($path, length($root));
        $rel =~ s{^/}{};
        if (!$opt{include_hidden} && $rel =~ m{(^|/)\.[^/]}) {
            $File::Find::prune = 1 if -d $path;
            return;
        }
        return if -l $path || !-f $path;
        my @st = stat $path;
        if (!@st) { $errors++; return; }
        my ($size, $mtime) = @st[7, 9];
        return if $size == 0 && !$opt{include_empty};
        return if $size < $opt{min_size};
        push @files, { path => $path, size => $size, mtime => $mtime };
    },
}, $root);

printf "Scanning %s\n%d files to check...\n", $root, scalar @files;

# --- staged matching: size -> sample hash -> full SHA-256 -------------------
my %by_size;
push @{ $by_size{ $_->{size} } }, $_ for @files;
my @candidates = map { @$_ } grep { @$_ > 1 } values %by_size;
printf "%d files share a size with another file.\n", scalar @candidates;

sub sample_hash {
    my ($f) = @_;
    my $size  = $f->{size};
    my $chunk = 65536;
    my $sha   = Digest::SHA->new(256);
    $sha->add("size:$size;");
    open my $fh, '<:raw', $f->{path} or return undef;
    for my $start (0, int($size / 2) - int($chunk / 2), $size - $chunk) {
        $start = 0 if $start < 0;
        seek $fh, $start, 0 or return undef;
        my $buf = '';
        my $got = read $fh, $buf, $chunk;
        return undef unless defined $got;
        $sha->add($buf);
    }
    close $fh;
    return $sha->hexdigest;
}
sub full_hash {
    my ($f) = @_;
    my $sha = Digest::SHA->new(256);
    open my $fh, '<:raw', $f->{path} or return undef;
    $sha->addfile($fh);
    close $fh;
    return $sha->hexdigest;
}

my %by_sample;
for my $f (@candidates) {
    my $key;
    if ($f->{size} <= 196608) { $key = "small:$f->{size}" }
    else {
        my $s = sample_hash($f);
        if (!defined $s) { $errors++; next; }
        $key = "$f->{size}:$s";
    }
    push @{ $by_sample{$key} }, $f;
}
my @finalists = map { @$_ } grep { @$_ > 1 } values %by_sample;
printf "Hashing %d likely matches in full...\n", scalar @finalists;

my %by_hash;
my $done = 0;
for my $f (@finalists) {
    my $h = full_hash($f);
    if (!defined $h) { $errors++; next; }
    my $g = $by_hash{"$f->{size}:$h"} ||= { hash => $h, size => $f->{size}, files => [] };
    push @{ $g->{files} }, $f;
    $done++;
    printf "\r  %d / %d", $done, scalar @finalists if $interactive && @finalists > 20;
}
print "\n" if $interactive && @finalists > 20;

my @groups = grep { @{ $_->{files} } > 1 } values %by_hash;
for my $g (@groups) {
    # Keep = oldest copy (ties: shortest path). Mark it, sort keep first.
    my @sorted = sort { $a->{mtime} <=> $b->{mtime}
                        || length($a->{path}) <=> length($b->{path})
                        || $a->{path} cmp $b->{path} } @{ $g->{files} };
    $sorted[0]{keep} = 1;
    $g->{files}  = \@sorted;
    $g->{wasted} = $g->{size} * (@sorted - 1);
}
@groups = sort { $b->{wasted} <=> $a->{wasted} || $b->{size} <=> $a->{size} } @groups;

my $copies = 0; $copies += @{ $_->{files} } - 1 for @groups;
my $wasted = 0; $wasted += $_->{wasted} for @groups;
printf "Done: %d duplicate groups, %d extra copies, %s reclaimable.%s\n",
    scalar @groups, $copies, fmt_bytes($wasted),
    $errors ? " ($errors file(s) could not be read and were skipped.)" : "";

# --- report ------------------------------------------------------------------
my $stamp = strftime "%Y%m%d-%H%M%S", localtime;
my $out = $opt{out} // "$ENV{HOME}/Desktop/DuplicateFinderReports/"
        . basename($root) . "-$stamp";
make_path($out);

open my $csv, '>:raw', "$out/duplicates.csv" or die "Cannot write $out/duplicates.csv: $!\n";
print $csv "group,sha256,size_bytes,role,modified,path\n";
my $gi = 0;
for my $g (@groups) {
    $gi++;
    for my $f (@{ $g->{files} }) {
        print $csv join(",", map { csv_cell($_) }
            $gi, $g->{hash}, $g->{size}, ($f->{keep} ? "keep" : "duplicate"),
            strftime("%Y-%m-%dT%H:%M:%S", localtime $f->{mtime}), $f->{path}), "\n";
    }
}
close $csv;

open my $html, '>:raw', "$out/report.html" or die "Cannot write $out/report.html: $!\n";
print $html <<'HEAD';
<!DOCTYPE html><html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Duplicate files report</title><style>
body{font-family:-apple-system,BlinkMacSystemFont,"Helvetica Neue",Arial,sans-serif;
background:#f5f5f7;color:#1d1d1f;margin:0}.wrap{max-width:980px;margin:0 auto;padding:32px 20px 64px}
h1{font-size:28px;margin:0 0 6px}.sub{color:#6e6e73;margin:0 0 22px}
.group{background:#fff;border:1px solid #d2d2d7;border-radius:16px;padding:16px 18px;margin-bottom:12px}
.group h3{margin:0 0 2px;font-size:16px}.meta{color:#6e6e73;font-size:13px;margin-bottom:8px}
.file{display:flex;gap:10px;align-items:baseline;padding:7px 0;border-top:1px solid #e5e5ea;font-size:14px}
.path{flex:1;word-break:break-all;font-family:ui-monospace,Menlo,monospace;font-size:13px}
.when{color:#6e6e73;white-space:nowrap;font-size:12px}
.badge{font-size:11px;font-weight:700;padding:2px 8px;border-radius:99px;white-space:nowrap}
.keep{background:#e6f4ea;color:#248a3d}.dup{background:#fdf0e3;color:#b25000}
@media(prefers-color-scheme:dark){body{background:#161617;color:#f5f5f7}
.group{background:#1f1f21;border-color:#3a3a3c}.file{border-color:#3a3a3c}}
</style></head><body><div class="wrap">
HEAD
printf $html "<h1>Duplicate files</h1>\n<p class=\"sub\">Folder: %s<br>Scanned %d files &middot; %d duplicate groups &middot; %d extra copies &middot; %s reclaimable. Oldest copy in each group is marked KEEP. Nothing was deleted or moved.</p>\n",
    esc($root), scalar @files, scalar @groups, $copies, fmt_bytes($wasted);
if (!@groups) {
    print $html "<p>No exact duplicates found.</p>\n";
}
for my $g (@groups) {
    printf $html "<div class=\"group\"><h3>%d copies &times; %s &mdash; reclaim %s</h3><div class=\"meta\">SHA-256 %s&hellip;</div>\n",
        scalar @{ $g->{files} }, fmt_bytes($g->{size}), fmt_bytes($g->{wasted}),
        substr($g->{hash}, 0, 16);
    for my $f (@{ $g->{files} }) {
        printf $html "<div class=\"file\"><span class=\"badge %s\">%s</span><span class=\"path\">%s</span><span class=\"when\">%s</span></div>\n",
            $f->{keep} ? "keep" : "dup", $f->{keep} ? "KEEP" : "DUPLICATE",
            esc($f->{path}), strftime("%Y-%m-%d", localtime $f->{mtime});
    }
    print $html "</div>\n";
}
print $html "</div></body></html>\n";
close $html;

print "Report: $out/report.html\nCSV:    $out/duplicates.csv\n";
if ($opt{open}) { system 'open', "$out/report.html"; }
if ($interactive) {
    print "Press Enter to close...";
    <STDIN>;
}
