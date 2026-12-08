#!/usr/bin/perl
# Stands in for `sudo-mfa cpbee`: gets  sh -c 'echo BASE64 | base64 -d | sh; echo "rc=$?"'  (the word in single quotes, as it
# goes to the remote shell) and answers the way sudo-mfa and the box would.
# Env FAKE_SUDO_MODE: ok (default: the script must be a reboot, then rc=0) | nosudo | rc1 | live | dropped | silent | hang
use strict;
use warnings;
use MIME::Base64 ();

my $mode = $ENV{FAKE_SUDO_MODE} || 'ok';
my $word = $ARGV[-1] // '';
$word =~ s/\A'|'\z//g;
my ($b64) = $word =~ /\Aecho (\S+) \|/ or die "unexpected word: $word\n";
my $script = MIME::Base64::decode_base64($b64);

if ( $mode eq 'nosudo' ) {
    # as seen live: the prompt has no newline, so sudo-mfa's message follows it on the same line
    print "[sudo] password for chris: sudo-mfa: login failed (it said: a password is required)\n";
    exit 1;
}
if ( $mode eq 'hang' )    { sleep 10; exit 0 }
if ( $mode eq 'dropped' ) { print "[sudo] password for chris: \nVerification code: \nConnection to cpbee closed by remote host.\n"; exit 255 }
if ( $mode eq 'silent' )  { exit 255 }
if ( $mode eq 'rc1' )     { print "Failed to reboot system via logind: Access denied\r\nrc=1\r\nConnection to cpbee closed.\r\n"; exit 0 }
if ( $mode eq 'live' ) {    # what a real run printed: a rejected first code, then ok, and ssh's goodbye after the rc line
    print "[sudo] password for chris: \r\nSorry, try again.\r\n[sudo] password for chris: \r\nVerification code: "
      . "sudo-mfa: same code again, waiting 8s for the next one\r\nok\r\nrc=0\r\nConnection to cpbee closed.\r\n";
    exit 0;
}
print "[sudo] password for chris: \r\nVerification code: \r\n";
print( $script =~ /\Asystemctl reboot\b/ ? "rc=0\r\n" : "rc=9\r\n" );
