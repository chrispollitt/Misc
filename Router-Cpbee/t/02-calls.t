use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use Router::Cpbee;

my $fake = [ $^X, "$Bin/lib/fake_ssh.pl" ];
sub router { Router::Cpbee->new( ssh => $fake, @_ ) }
sub mode   { $ENV{FAKE_SSH_MODE} = shift; $ENV{FAKE_PING} = shift // 'yes' }

mode('normal');
my $r = router();

# through the real open2 plumbing
is( scalar( () = $r->hosts ), 6, 'hosts over the pipe' );
is( scalar( () = $r->hosts( active => 1 ) ), 4, 'active hosts' );
is_deeply( [ map { $_->[2] } $r->clients ], [ qw(cmprinter cmlaptop cmdesktop) , '' ], 'clients rows: ip, mac, name' );
is( ( $r->clients )[0][0], '192.168.10.66', 'client ip first' );
is( $r->wan->{gateway}, '192.0.2.254', 'wan' );
is( $r->device->{model}, 'cpbee', 'device' );
ok( $r->internet_up, 'internet up' );
ok( $r->internet_up( probe => '1.1.1.1' ), 'probe answered' );
ok( $r->internet_up( probe => 'example.com:80' ), 'probe with host:port' );
mode( 'normal', 'no' );
ok( !$r->internet_up( probe => '1.1.1.1' ), 'probe unanswered: down' );
ok( $r->internet_up, 'without probe the link state decides' );
eval { $r->internet_up( probe => '1.1.1.1; rm -rf /' ) };
like( $@, qr/bad probe/, 'probe target is validated, not passed to a shell' );
ok( $r->login, 'login = reachability check' );

# the script sent is read-only and fixed
my @sent;
my $spy = Router::Cpbee->new( runner => sub { push @sent, $_[0]; open( my $f, '<', "$Bin/data/snapshot.txt" ); local $/; <$f> } );
$spy->hosts;
is( scalar @sent, 1, 'one round trip per call' );
( my $plain = $sent[0] ) =~ s{2>/dev/null}{}g;
unlike( $plain, qr/\b(?:rm|mv|tee|sudo|systemctl|reboot|dd)\b|>/, 'snapshot script has no write, redirect or privileged commands' );
like( $sent[0], qr/networkctl status wan0 /, 'wan interface name in the script' );

# bad construction
eval { Router::Cpbee->new( wan => 'wan0; reboot' ) };
like( $@, qr/bad interface name/, 'interface names validated' );
eval { Router::Cpbee->new( host => 'cpbee;id' ) };
like( $@, qr/bad host name/, 'host validated' );

# ssh down / silent
mode('down');
eval { router()->hosts };
like( $@, qr/no output from cpbee/, 'unreachable box explained' );
eval { router( ssh => [ $^X, '-e', 'sleep 5' ], timeout => 1 )->hosts };
like( $@, qr/no answer in 1s/, 'timeout' );

# reboot
mode('normal');
eval { $r->reboot };
like( $@, qr/confirm => 1/, 'reboot refused without confirm' );
eval { $r->reboot( confirm => 'yes' ) };
like( $@, qr/confirm => 1/, 'only confirm => 1' );

# the reboot itself goes through sudo-mfa: a stand-in that answers the way sudo-mfa and the box do
my @fsudo = ( $^X, "$Bin/lib/fake_sudo_mfa.pl", 'cpbee' );
sub sudo_mode { $ENV{FAKE_SUDO_MODE} = shift }
sub rrouter { router( sudo => [@fsudo], @_ ) }
mode('normal');
sudo_mode('ok');
ok( rrouter()->reboot( confirm => 1 ), 'rc=0 = success (and the script sent was systemctl reboot)' );
sudo_mode('nosudo');
eval { rrouter()->reboot( confirm => 1 ) };
like( $@, qr/refused the reboot \(sudo-mfa: login failed \(it said: a password is required\); no answer from the script.*check that this works: \S+ \S+fake_sudo_mfa\.pl cpbee true\)/,
    'sudo-mfa not getting in is an error, with what it said and what to try' );
unlike( $@, qr/\[sudo\] password for/, '... prompt left out' );
sudo_mode('rc1');
eval { rrouter()->reboot( confirm => 1 ) };
like( $@, qr/refused the reboot \(Failed to reboot system via logind: Access denied\)/, 'the box refusing: its message' );
sudo_mode('live');
ok( rrouter()->reboot( confirm => 1 ), 'rc=0 followed by ssh\'s "Connection ... closed." is still success' );
sudo_mode('dropped');
ok( rrouter()->reboot( confirm => 1 ), 'connection dropping during reboot = success' );
sudo_mode('silent');
ok( rrouter()->reboot( confirm => 1 ), 'no output at all (ssh gone) = success too' );
sudo_mode('hang');
eval { rrouter( sudo_timeout => 1 )->reboot( confirm => 1 ) };
like( $@, qr/no answer in 1s/, 'sudo-mfa hanging is not "going down"' );
sudo_mode('ok');
mode('down');
eval { rrouter()->reboot( confirm => 1 ) };
like( $@, qr/no output from cpbee/, 'unreachable box: reboot does NOT report success' );
mode('normal');
eval { Router::Cpbee->new( sudo => 'sudo -n' ) };
like( $@, qr/bad sudo command/, 'sudo must be a list of words' );

mode('normal');
ok( router()->wait_until_up( timeout => 3, interval => 1 ), 'wait_until_up when it answers' );
mode('down');
ok( !router()->wait_until_up( timeout => 1, interval => 1 ), 'wait_until_up gives up' );

done_testing;
