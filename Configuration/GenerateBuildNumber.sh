#!/bin/sh
set -eu

# Share a counter across configurations and assign one number to the app and widget.
build_number=$(/usr/bin/perl -MFcntl=:flock -e '
    use strict;
    use warnings;
    my ($counter, $initial) = @ARGV;
    open my $lock, ">>", "$counter.lock" or die $!;
    flock $lock, LOCK_EX or die $!;
    my $number = $initial;
    if (-e $counter) {
        open my $previous, "<", $counter or die $!;
        my $last = <$previous>;
        defined $last && $last =~ /\A[0-9]+\s*\z/ or die "Invalid build counter: $counter\n";
        $number = $last + 1 if $last >= $initial;
    }
    open my $next, ">", "$counter.tmp" or die $!;
    print {$next} "$number\n" or die $!;
    close $next or die $!;
    rename "$counter.tmp", $counter or die $!;
    print $number;
' "${SRCROOT}/Configuration/.build-number" 104)

/bin/mkdir -p "${BUILT_PRODUCTS_DIR}"
printf '%s\n' "$build_number" > "${BUILT_PRODUCTS_DIR}/WaypointBuildNumber"
