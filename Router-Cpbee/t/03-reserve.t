use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib";
use File::Temp qw(tempdir);
use Router::Cpbee;

# The write script is run for real, by sh, against a temporary dnsmasq.d, with a fake dnsmasq (--test), a fake
# restart command and no sudo. Reads are answered from t/data/snapshot.txt with the dnsmasq part taken from that
# directory, so what a call wrote is what the next call reads.
plan skip_all => 'needs a POSIX sh' unless eval { system( 'sh', '-c', 'exit 0' ) == 0 };

sub slurp { my $f = shift; open( my $h, '<', $f ) or return ''; local $/; return scalar <$h> }
sub spew  { my ( $f, $t, $x ) = @_; open( my $h, '>', $f ) or die "$f: $!"; print $h $t; close $h; chmod 0755, $f if $x }
sub nlines { my @l = grep { length } split /\n/, slurp(shift); return scalar @l }

my $base = slurp("$Bin/data/snapshot.txt");
my $HDR  = "# managed by Router::Cpbee (cpbee-router reserve / unreserve); setup-router.sh leases has its own file\n";
my $SPARE = "dhcp-host=02:00:00:00:10:aa,spare,192.168.10.90\n";

sub fixture {
    my %o   = @_;
    my $dir = tempdir( CLEANUP => 1 );
    my $dm  = "$dir/dnsmasq.d";
    mkdir $dm or die $!;
    my $file = "$dm/reservations.conf";
    spew( $file, $HDR . $SPARE ) if $o{seed};
    spew( "$dir/dnsmasq",
        "#!/bin/sh\ngrep -qi badname '$file' 2>/dev/null && { echo 'dnsmasq: bad name'; exit 1; }\nexit 0\n", 1 );
    spew( "$dir/restart", "#!/bin/sh\necho x >> '$dir/restarts'\n[ -e '$dir/failrestart' ] && exit 1\nexit 0\n", 1 );
    spew( "$dir/nosudo",  "#!/bin/sh\nprintf '%s' '[sudo] password for chris: '\necho 'sudo-mfa: login failed (it said: a password is required)'\nexit 1\n", 1 );
    my $runner = sub {
        my ($script) = @_;
        if ( $script =~ /=== end/ ) {
            my $res = slurp($file);
            ( my $t = $base ) =~ s/^dhcp-host=02:00:00:00:10:aa,spare,.*\n//mg;
            $t =~ s/(=== dnsmasq\n.*?)(?==== reserved)/$1$res/s;
            $t =~ s/(=== reserved\n).*?(?==== online)/$1$res/s;
            return $t;
        }
        spew( "$dir/script.sh", $script );
        return scalar `sh "$dir/script.sh" 2>&1`;
    };
    # sudo => []: no sudo-mfa here, the script is run by `sh -c` itself, through the same base64 pipe as on cpbee
    my %new = ( runner => $runner, dnsmasq_d => $dm, dnsmasq => "$dir/dnsmasq", restart => "$dir/restart", sudo => [], local => 1 );
    return { dir => $dir, file => $file, restarts => "$dir/restarts", new => sub { Router::Cpbee->new( %new, @_ ) },
             r => Router::Cpbee->new(%new) };
}

# ---- reading
{
    my $f = fixture( seed => 1 );
    my $r = $f->{r};
    is_deeply( [ map { "$_->{ip}/$_->{managed}" } $r->reservations ],
        [ qw(192.168.10.66/0 192.168.10.73/0 192.168.10.77/0 192.168.10.90/1) ], 'reservations() from all files, one managed' );
    is_deeply( $r->dhcp_range, { start => '192.168.10.100', end => '192.168.10.250', enabled => 1 }, 'dhcp_range()' );
}

# ---- reserve
{
    my $f = fixture();    # no reservations.conf yet
    my $r = $f->{r};
    my %new = ( mac => '02-00-00-00-10-BB', ip => '192.168.10.20', name => 'printer2' );

    eval { $r->reserve(%new) };
    like( $@, qr/reserve needs confirm => 1/, 'refused without confirm' );
    eval { $r->reserve( %new, confirm => 'yes' ) };
    like( $@, qr/reserve needs confirm => 1/, 'only confirm => 1' );
    ok( $r->reserve( %new, dry_run => 1 ), 'dry run passes the checks' );
    ok( !-e $f->{file}, '... and writes nothing' );

    ok( $r->reserve( %new, confirm => 1 ), 'reserve' );
    is( slurp( $f->{file} ), $HDR . "dhcp-host=02:00:00:00:10:bb,printer2,192.168.10.20\n",
        'file created with a header and the line (mac normalised)' );
    is( nlines( $f->{restarts} ), 1, 'dnsmasq restarted once' );
    my ($got) = grep { $_->{mac} eq '02:00:00:00:10:bb' } $r->reservations;
    is_deeply( $got, { name => 'printer2', ip => '192.168.10.20', mac => '02:00:00:00:10:bb', managed => 1 }, 'read back' );

    ok( $r->reserve( mac => 'AABBCCDDEEFF', ip => '192.168.10.21', confirm => 1 ), 'reserve without a name' );
    like( slurp( $f->{file} ), qr/^dhcp-host=aa:bb:cc:dd:ee:ff,192\.168\.10\.21$/m, '... mac,ip only' );
    is( nlines( $f->{file} ), 3, 'earlier lines kept' );

    for my $t (
        [ { mac => 'nonsense', ip => '192.168.10.30' },                 qr/invalid MAC/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.300' },       qr/invalid IP/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.20.5' },         qr/not in the LAN/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.1' },         qr/cpbee itself/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.255' },       qr/network or broadcast/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.0' },         qr/network or broadcast/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.100' },       qr/inside the DHCP pool/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.250' },       qr/inside the DHCP pool/ ],
        [ { mac => '02:00:00:00:10:bb', ip => '192.168.10.30' },        qr/already has a reservation \(192\.168\.10\.20\)/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.20' },        qr/already reserved for 02:00:00:00:10:bb/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.77' },        qr/already reserved for 02:00:00:00:10:4d/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.30', name => 'PRINTER2' }, qr/name 'PRINTER2' is already used/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.30', name => 'bad name' }, qr/invalid name/ ],
        [ { mac => '02:00:00:00:10:cc', ip => '192.168.10.30', name => "x';reboot" }, qr/invalid name/ ],
      )
    {
        my ( $args, $re ) = @$t;
        eval { $r->reserve( %$args, dry_run => 1 ) };
        like( $@, $re, "refused: " . ( $@ =~ s/ at \S+ line.*//sr ) );
    }
    is( nlines( $f->{file} ), 3, 'none of the refusals wrote anything' );
    is( nlines( $f->{restarts} ), 2, '... or restarted dnsmasq' );
}

# ---- an address in use by something that is not in dnsmasq at all (a static device)
{
    my $t = $base =~ s/(=== neigh\n\[)/$1\{"dst":"192.168.10.30","dev":"lan0","lladdr":"02:00:00:00:10:30","state":["REACHABLE"]\},/r;
    my $snap = Router::Cpbee::parse_snapshot($t);
    eval { Router::Cpbee::check_reservation( $snap, mac => '02:00:00:00:10:cc', ip => '192.168.10.30' ) };
    like( $@, qr/in use now by 02:00:00:00:10:30; reserve it for that MAC/, 'active static device holds the address' );
    my $ok = Router::Cpbee::check_reservation( $snap, mac => '02:00:00:00:10:30', ip => '192.168.10.30', name => 'dev30' );
    is_deeply( $ok, { mac => '02:00:00:00:10:30', ip => '192.168.10.30', name => 'dev30' }, '... but reservable for its own MAC' );
}

# ---- unreserve
{
    my $f = fixture( seed => 1 );
    my $r = $f->{r};
    eval { $r->unreserve( mac => '02:00:00:00:10:aa' ) };
    like( $@, qr/unreserve needs confirm => 1/, 'refused without confirm' );
    eval { $r->unreserve( mac => '02:00:00:00:10:99', dry_run => 1 ) };
    like( $@, qr/has no reservation/, 'unknown MAC' );
    eval { $r->unreserve( mac => '02:00:00:00:10:4d', dry_run => 1 ) };
    like( $@, qr/not in reservations\.conf .* middle\/devices\.txt/s, "a reservation from leases.conf is not ours to remove" );
    ok( $r->unreserve( mac => '02:00:00:00:10:aa', dry_run => 1 ), 'dry run' );
    is( slurp( $f->{file} ), $HDR . $SPARE, '... changes nothing' );
    ok( $r->unreserve( mac => '02:00:00:00:10:AA', confirm => 1 ), 'unreserve' );
    is( slurp( $f->{file} ), $HDR, 'only the header is left' );
    is( nlines( $f->{restarts} ), 1, 'dnsmasq restarted' );
    ok( !( grep { $_->{mac} eq '02:00:00:00:10:aa' } $r->reservations ), 'gone' );
}

# ---- things going wrong: the old file is put back
{
    my $f = fixture( seed => 1 );
    my $r = $f->{r};
    eval { $r->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', name => 'BADNAME', confirm => 1 ) };
    like( $@, qr/dnsmasq rejected the change, old file put back: dnsmasq: bad name/, 'dnsmasq --test failing' );
    is( slurp( $f->{file} ), $HDR . $SPARE, '... file restored' );
    ok( !-e $f->{restarts}, '... and dnsmasq not restarted' );

    spew( "$f->{dir}/failrestart", '' );
    eval { $r->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ) };
    like( $@, qr/did not restart with the change, old file put back/, 'restart failing' );
    is( slurp( $f->{file} ), $HDR . $SPARE, '... file restored' );
    is( nlines( $f->{restarts} ), 2, '... and a restart tried again with the old file' );
    unlink "$f->{dir}/failrestart";

    my $g = fixture();    # no file at all: a failed first write leaves no file
    eval { $g->{r}->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', name => 'BADNAME', confirm => 1 ) };
    like( $@, qr/dnsmasq rejected/, 'first write rejected' );
    ok( !-e $g->{file}, '... and no file left behind' );

    my $ns = $f->{new}->( sudo => [ "$f->{dir}/nosudo" ] );
    eval { $ns->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ) };
    like( $@, qr/refused the change \(sudo-mfa: login failed \(it said: a password is required\); no answer from the script.*check that this works: \S+nosudo true\)/,
        'sudo-mfa refusing: its message kept, the prompt dropped, nothing changed' );
    unlike( $@, qr/\[sudo\] password for/, '... prompt text left out' );

    spew( "$f->{dir}/slow", "#!/bin/sh\nsleep 5\n", 1 );
    my $sl = $f->{new}->( sudo => [ "$f->{dir}/slow" ], sudo_timeout => 1 );
    eval { $sl->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ) };
    like( $@, qr/no answer in 1s/, 'sudo-mfa hanging: timeout' );
    is( slurp( $f->{file} ), $HDR . $SPARE, '... file untouched' );

    # ssh prints "Connection to cpbee closed." after the script's rc= line (seen live): the change still counts
    spew( "$f->{dir}/trailer", "#!/bin/sh\n\"\$@\"\necho 'Connection to cpbee closed.'\n", 1 );
    my $tr = $f->{new}->( sudo => [ "$f->{dir}/trailer" ] );
    ok( $tr->reserve( mac => '02:00:00:00:10:dd', ip => '192.168.10.41', confirm => 1 ), 'text after the rc= line is ignored' );
    like( slurp( $f->{file} ), qr/^dhcp-host=02:00:00:00:10:dd,192\.168\.10\.41$/m, '... and the change was made' );
    unlink "$f->{dir}/trailer";

    my $nr = $f->{new}->( restart => '' );
    ok( $nr->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ), 'restart => "" writes without restarting' );
    is( nlines( $f->{restarts} ), 3, '... no further restart (the one before it was the trailer case)' );
}

# ---- how sudo-mfa is called
{
    is_deeply( Router::Cpbee->new( local => 0 )->{sudo}, [ 'sudo-mfa', 'cpbee' ],  'default: sudo-mfa HOST' );
    is_deeply( Router::Cpbee->new( local => 1 )->{sudo}, [ 'sudo-mfa', '--local' ], 'on cpbee itself: sudo-mfa --local' );
    is_deeply( Router::Cpbee->new( host => 'cpbee.cmnet', local => 0 )->{sudo}, [ 'sudo-mfa', 'cpbee.cmnet' ], 'the host given' );

    my $f = fixture( seed => 1 );
    spew( "$f->{dir}/rec", "#!/bin/sh\nfor a in \"\$@\"; do printf '%s\\n' \"\$a\"; done > '$f->{dir}/args'\necho 'rc=0'\n", 1 );
    my $remote = $f->{new}->( sudo => [ "$f->{dir}/rec", 'cpbee' ], local => 0 );
    eval { $remote->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ) };    # the write is only recorded
    like( $@, qr/not in its reservations/, 'a stand-in that changes nothing is noticed' );
    my @a = split /\n/, slurp("$f->{dir}/args");
    is_deeply( [ @a[ 0, 1, 2 ] ], [ 'cpbee', 'sh', '-c' ], 'sudo-mfa HOST sh -c ...' );
    like( $a[3], qr/\A'echo [A-Za-z0-9+\/=]+ \| base64 -d \| sh; echo "rc=\$\?"'\z/, 'one word, in single quotes for the remote shell' );
    my ($b64) = $a[3] =~ /echo ([A-Za-z0-9+\/=]+) \|/;
    like( MIME::Base64::decode_base64($b64), qr/dhcp-host=02:00:00:00:10:cc,192\.168\.10\.40/, 'the script is in it' );
    my $local = $f->{new}->( sudo => [ "$f->{dir}/rec", '--local' ], local => 1 );
    eval { $local->reserve( mac => '02:00:00:00:10:cc', ip => '192.168.10.40', confirm => 1 ) };
    @a = split /\n/, slurp("$f->{dir}/args");
    unlike( $a[3], qr/\A'/, 'local: the word is not quoted (no shell in between)' );
}

# ---- the settings that go into the script are validated
for my $bad ( [ restart => 'x; rm -rf /' ], [ restart => 'x `id`' ], [ sudo => "sudo -n" ], [ sudo => [ 'sudo-mfa', 'x y' ] ], [ sudo => [ "x'" ] ], [ dnsmasq => 'dnsmasq; id' ],
    [ dnsmasq_d => "/etc/x'y" ], [ dnsmasq_d => 'relative' ] )
{
    eval { Router::Cpbee->new(@$bad) };
    like( $@, qr/bad (?:restart|sudo|dnsmasq)/, "refused $bad->[0] => '$bad->[1]'" );
}

done_testing;
