use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);
use lib "$Bin/../lib", "$Bin/lib";
use Router::Actiontec::T3200M;
use FakeRouter;

sub router {
    my ($fake) = @_;
    return Router::Actiontec::T3200M->new( host => 'cmrouter', ua => $fake, user => 'admin', password => 'hunter2' );
}
sub posts { scalar grep { /POST .*dhcpdstaticlease/ } $_[0]->log_of }

# --- helpers that need no router
is( Router::Actiontec::T3200M::normalize_mac('AA:bb:CC:dd:EE:ff'), 'aa:bb:cc:dd:ee:ff', 'mac: colons, any case' );
is( Router::Actiontec::T3200M::normalize_mac('aa-bb-cc-dd-ee-ff'), 'aa:bb:cc:dd:ee:ff', 'mac: dashes' );
is( Router::Actiontec::T3200M::normalize_mac('aabbccddeeff'),      'aa:bb:cc:dd:ee:ff', 'mac: twelve hex digits' );
ok( !defined Router::Actiontec::T3200M::normalize_mac($_), "mac: '$_' is not one" )
  for 'aa:bb:cc:dd:ee', 'aa:bb:cc:dd:ee:ff:00', 'aa:bb-cc:dd-ee:ff', 'gg:bb:cc:dd:ee:ff', '', 'aabbccddeef';

# --- the page parses (entities in the MACs, the pool, the hosts, the key)
{
    my $p = Router::Actiontec::T3200M::parse_reservation_page( FakeRouter->new->reservation_page );
    is_deeply( $p->{reservations},
        [ { name => 'NAS-Box', ip => '192.168.1.68', mac => '02:00:00:00:00:ff' },
          { name => '192.168.1.71', ip => '192.168.1.71', mac => '02:00:00:00:00:71' } ],
        'reservations: name, ip, mac (&#58; decoded)' );
    is_deeply( $p->{range}, { start => '192.168.1.64', end => '192.168.1.253', enabled => 1 }, 'the pool' );
    is( scalar @{ $p->{hosts} }, 3, 'hosts from hostinfo' );
    is( $p->{session_key}, '812345678', 'the page session key' );
    eval { Router::Actiontec::T3200M::parse_reservation_page('<html>login</html>') };
    like( $@, qr/no reservation list/, 'a page without the list is an error' );
    my $none = FakeRouter->new( reservations => [] )->reservation_page;
    is_deeply( Router::Actiontec::T3200M::parse_reservation_page($none)->{reservations}, [], 'an empty list' );
}

# --- reading needs a login
{
    my $fake = FakeRouter->new;
    my $r    = router($fake);
    eval { $r->reservations };
    like( $@, qr/logged-in session/, 'reservations: login first' );
    $r->login;
    is( scalar( () = $r->reservations ), 2, 'reservations after login' );
    is( $r->dhcp_range->{start}, '192.168.1.64', 'dhcp_range' );
    is( posts($fake), 0, 'reading made no POST to the lease command' );
}

# --- reserve: every refusal sends nothing
{
    my $fake = FakeRouter->new;
    my $r    = router($fake)->login;
    my %ok   = ( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100' );
    my @bad  = (
        [ 'no confirm',              { %ok },                                      qr/confirm => 1/ ],
        [ "confirm => 'yes'",        { %ok, confirm => 'yes' },                    qr/confirm => 1/ ],
        [ 'bad MAC',                 { %ok, confirm => 1, mac => 'nope' },         qr/invalid MAC/ ],
        [ 'bad IP',                  { %ok, confirm => 1, ip => '192.168.1.300' }, qr/invalid IP/ ],
        [ 'IP below the pool',       { %ok, confirm => 1, ip => '192.168.1.10' },  qr/outside the DHCP pool/ ],
        [ 'IP above the pool',       { %ok, confirm => 1, ip => '192.168.1.254' }, qr/outside the DHCP pool/ ],
        [ 'MAC already reserved',    { %ok, confirm => 1, mac => '02-00-00-00-00-FF' }, qr/already has a reservation \(192\.168\.1\.68\)/ ],
        [ 'IP already reserved',     { %ok, confirm => 1, ip => '192.168.1.68' },  qr/already reserved for 02:00:00:00:00:ff/ ],
        [ 'IP in use by another MAC', { %ok, confirm => 1, ip => '192.168.1.90' }, qr/in use now by 02:00:00:00:00:90/ ],
    );
    for my $b (@bad) {
        eval { $r->reserve( %{ $b->[1] } ) };
        like( $@, $b->[2], "reserve refused: $b->[0]" );
    }
    is( posts($fake), 0, 'none of the refusals sent anything' );
    is( scalar( () = $r->reservations ), 2, 'router list unchanged' );
}
{
    my $fake = FakeRouter->new;
    eval { router($fake)->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100', confirm => 1 ) };
    like( $@, qr/logged-in session/, 'reserve: not logged in' );
    $fake = FakeRouter->new( dhcp_enabled => 0 );
    eval { router($fake)->login->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100', confirm => 1 ) };
    like( $@, qr/DHCP server is disabled/, 'reserve: DHCP server off' );
    is( posts($fake), 0, '  nothing sent' );
}

# --- reserve: the real call
{
    my $fake = FakeRouter->new;
    my $r    = router($fake)->login;
    ok( $r->reserve( mac => 'AA-BB-CC-DD-EE-01', ip => '192.168.1.100', confirm => 1 ), 'reserve works' );
    is_deeply( $fake->{last_cmd},
        { action => 'add', mac => 'aa:bb:cc:dd:ee:01', static_ip => '192.168.1.100', sessionKey => '812345678' },
        'the request: action, mac (normalized), static_ip, sessionKey - and no needthankyou (the live router ignores a request that has it)' );
    is( posts($fake), 1, 'exactly one request' );
    ok( ( grep { $_->{mac} eq 'aa:bb:cc:dd:ee:01' && $_->{ip} eq '192.168.1.100' } $r->reservations ), 'now in the list' );
    # the in-use check lets the same MAC take an address it is using
    ok( $r->reserve( mac => '02:00:00:00:00:90', ip => '192.168.1.90', confirm => 1 ), 'a client may reserve the address it is using' );
}

# --- dry_run: every check, nothing sent
{
    my $fake = FakeRouter->new;
    my $r    = router($fake)->login;
    ok( $r->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100', dry_run => 1 ), 'dry_run reserve passes its checks without confirm' );
    ok( $r->unreserve( mac => '02:00:00:00:00:ff', dry_run => 1 ), 'dry_run unreserve passes its checks without confirm' );
    is( posts($fake), 0, '  and sent nothing' );
    eval { $r->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.10', dry_run => 1 ) };
    like( $@, qr/outside the DHCP pool/, 'dry_run still refuses a bad request' );
    eval { $r->unreserve( mac => 'aa:bb:cc:dd:ee:01', dry_run => 1 ) };
    like( $@, qr/has no reservation/, '  (unreserve too)' );
    is( scalar( () = $r->reservations ), 2, 'router list unchanged' );
}

# --- reserve: the router says yes and does nothing
{
    my $fake = FakeRouter->new( ignore_cmds => 1 );
    my $r    = router($fake)->login;
    eval { $r->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100', confirm => 1 ) };
    like( $@, qr/not in its reservation list/, 'a request the router ignored is an error' );
}
# --- reserve: the router refuses the request (session gone, wrong key)
{
    my $fake = FakeRouter->new;
    my $r    = router($fake)->login;
    $fake->{sessions} = 0;
    eval { $r->reserve( mac => 'aa:bb:cc:dd:ee:01', ip => '192.168.1.100', confirm => 1 ) };
    like( $@, qr/refused the reservation page/, 'session lost: an error, not a silent success' );
}

# --- unreserve
{
    my $fake = FakeRouter->new;
    my $r    = router($fake)->login;
    eval { $r->unreserve( mac => '02:00:00:00:00:ff' ) };
    like( $@, qr/confirm => 1/, 'unreserve: no confirm' );
    eval { $r->unreserve( mac => 'nope', confirm => 1 ) };
    like( $@, qr/invalid MAC/, 'unreserve: bad MAC' );
    eval { $r->unreserve( mac => 'aa:bb:cc:dd:ee:01', confirm => 1 ) };
    like( $@, qr/has no reservation/, 'unreserve: not reserved' );
    is( posts($fake), 0, 'refusals sent nothing' );
    ok( $r->unreserve( mac => '02:00:00:00:00:FF', confirm => 1 ), 'unreserve works' );
    is_deeply( $fake->{last_cmd},
        { action => 'remove', rmLst => '02:00:00:00:00:ff', sessionKey => '812345678' },
        'the request: action, rmLst, sessionKey - and no needthankyou' );
    ok( !( grep { $_->{mac} eq '02:00:00:00:00:ff' } $r->reservations ), 'gone from the list' );
    is( scalar( () = $r->reservations ), 1, 'the other reservation is untouched' );
}
{
    my $fake = FakeRouter->new( ignore_cmds => 1 );
    my $r    = router($fake)->login;
    eval { $r->unreserve( mac => '02:00:00:00:00:ff', confirm => 1 ) };
    like( $@, qr/still in its reservation list/, 'a remove the router ignored is an error' );
}
{
    my $fake = FakeRouter->new;
    eval { router($fake)->unreserve( mac => '02:00:00:00:00:ff', confirm => 1 ) };
    like( $@, qr/logged-in session/, 'unreserve: not logged in' );
}

done_testing;
