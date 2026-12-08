#!/usr/bin/perl
# Stands in for `ssh cpbee sh -s`: reads the script on stdin, answers like cpbee.
# Env FAKE_SSH_MODE: normal (default) | down.  (Root commands do not come through here: see fake_sudo_mfa.pl.)
use strict;
use warnings;
use File::Basename qw(dirname);

my $script = do { local $/; <STDIN> };
my $mode   = $ENV{FAKE_SSH_MODE} || 'normal';
exit 255 if $mode eq 'down';

if ( $script =~ /=== end/ ) {
    open( my $f, '<', dirname(__FILE__) . '/../data/snapshot.txt' ) or die $!;
    local $/;
    print scalar <$f>;
}
elsif ( $script =~ m{/dev/tcp/} ) {
    print( ( $ENV{FAKE_PING} || 'yes' ) . "\n" );
}
else { print "cpbee\n" }
