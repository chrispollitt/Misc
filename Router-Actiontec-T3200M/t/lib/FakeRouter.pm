package FakeRouter;

# A fake LWP-like user agent that plays the router: serves t/data/home.tmpl,
# accepts login.cgi only for the right user and (RSA-decrypted) password, and
# records every request. No network, no real router.

use strict;
use warnings;
use HTTP::Response;
use MIME::Base64 qw(decode_base64);
use Math::BigInt;
use File::Basename qw(dirname);

my $DATA = dirname(__FILE__) . '/../data';

sub slurp { open( my $f, '<', $_[0] ) or die "$_[0]: $!"; local $/; my $s = <$f>; $s =~ s/\s+\z//; $s }
sub modulus { slurp("$DATA/testkey.n") }
sub privexp { slurp("$DATA/testkey.d") }

sub new {
    my ( $class, %a ) = @_;
    return bless {
        user     => 'admin',
        password => 'hunter2',
        link     => 'Up',
        isp      => 'Connected',
        locked   => 0,
        sessions => 0,
        log      => [],
        # DHCP reservation page (invented addresses; "reservations" is [name, ip, mac])
        dhcp_start   => '192.168.1.64',
        dhcp_end     => '192.168.1.253',
        dhcp_enabled => 1,
        reservations => [ [ 'NAS-Box', '192.168.1.68', '02:00:00:00:00:ff' ], [ '192.168.1.71', '192.168.1.71', '02:00:00:00:00:71' ] ],
        # "name/ip/mac/medium/addressing/active"; 192.168.1.90 is in use by a client without a reservation
        hostinfo     => 'phone/192.168.1.70/02&#58;00&#58;00&#58;00&#58;00&#58;0a/802.11/DHCP/1|guest/192.168.1.90/02&#58;00&#58;00&#58;00&#58;00&#58;90/802.11/DHCP/1|old/192.168.1.91/02&#58;00&#58;00&#58;00&#58;00&#58;91/802.11/DHCP/0',
        %a,
    }, $class;
}

# the admin page: reservations as the router writes them (JSON, ':' as &#58;)
sub reservation_page {
    my ($self) = @_;
    my @rows = map { sprintf '{"DeviceName": "%s", "MACAddress": "%s", "IPAddress": "%s", "Icon": -1}', $_->[0], do { ( my $m = $_->[2] ) =~ s/:/&#58;/g; $m }, $_->[1] } @{ $self->{reservations} };
    return join "\n",
      '<html><script>',
      "var dhcpStart = htmlDecodeStr('$self->{dhcp_start}');",
      "var dhcpEnd = htmlDecodeStr('$self->{dhcp_end}');",
      "var dhcpEnbl = '$self->{dhcp_enabled}';",
      "var StaticAddress = [" . join( ', ', @rows ) . "];",
      "var hostinfo = '$self->{hostinfo}';",
      "var sessionKey='812345678';",
      '</script></html>';
}

sub log_of { @{ $_[0]{log} } }

sub page {
    my ($self) = @_;
    my $t = slurp("$DATA/home.tmpl");
    my %v = (
        LINK       => $self->{link},
        ISP        => $self->{isp},
        USER       => $self->{sessions} ? $self->{user} : '',
        LOCKED     => $self->{locked} ? 1 : 0,
        SESSIONKEY => $self->{sessions} ? '812345678' : '0',
        MODULUS    => modulus(),
    );
    $t =~ s/\@\@(\w+)\@\@/$v{$1}/g;
    return $t;
}

sub _ok { my ( $s, $body ) = @_; my $r = HTTP::Response->new( 200, 'OK' ); $r->content_type('text/html'); $r->content($body); $r }

sub get {
    my ( $self, $url ) = @_;
    push @{ $self->{log} }, "GET $url";
    return $self->_ok( $self->page )         if $url =~ m{^http://[^/]+/$};
    if ( $url =~ m{/logout\.cgi\?sessionKey=(\d+)$} ) {
        $self->{sessions} = 0;
        return $self->_ok('bye');
    }
    if ( $url =~ m{/advancedsetup_dhcpreservation\.html$} ) {
        return HTTP::Response->new( 403, 'Forbidden' ) unless $self->{sessions};
        return $self->_ok( $self->reservation_page );
    }
    if ( $url =~ m{/rebootinfo\.html$} ) {
        return HTTP::Response->new( 403, 'Forbidden' ) unless $self->{sessions};
        $self->{rebooted}++;
        return $self->_ok('<html>rebooting</html>');
    }
    return HTTP::Response->new( 404, 'Not Found' );
}

sub post {
    my ( $self, $url, $form ) = @_;
    $form = { @$form } if ref $form eq 'ARRAY';    # the module sends the lease command as ordered pairs
    push @{ $self->{log} }, "POST $url";
    if ( $url =~ m{/dhcpdstaticlease\.cmd$} ) {
        return HTTP::Response->new( 403, 'Forbidden' ) unless $self->{sessions};
        $self->{last_cmd} = {%$form};
        push @{ $self->{cmds} }, {%$form};
        return HTTP::Response->new( 403, 'Forbidden' ) unless ( $form->{sessionKey} // '' ) eq '812345678';
        # as the real T3200M: with the page's needthankyou field it says "Thank you." and changes nothing
        return $self->_ok('<html>Thank you.</html>') if exists $form->{needthankyou};
        unless ( $self->{ignore_cmds} ) {
            if ( ( $form->{action} // '' ) eq 'add' ) {
                push @{ $self->{reservations} }, [ $form->{static_ip}, $form->{static_ip}, $form->{mac} ];
            }
            elsif ( ( $form->{action} // '' ) eq 'remove' ) {
                $self->{reservations} = [ grep { $_->[2] ne $form->{rmLst} } @{ $self->{reservations} } ];
            }
        }
        return $self->_ok('<html>thank you</html>');
    }
    return HTTP::Response->new( 404, 'Not Found' ) unless $url =~ m{/login\.cgi$};
    $self->{last_form} = {%$form};

    my $cipher = decode_base64( $form->{inputPassword} // '' );
    my $c      = Math::BigInt->from_hex( '0x' . unpack( 'H*', $cipher ) );
    my $m      = $c->bmodpow( Math::BigInt->from_hex( '0x' . privexp() ), Math::BigInt->from_hex( '0x' . modulus() ) );
    my $hex    = substr( $m->as_hex, 2 );
    my $k      = length( modulus() ) / 2;
    $hex = ( '0' x ( 2 * $k - length $hex ) ) . $hex;
    my $em = pack( 'H*', $hex );
    my ($plain) = $em =~ /\A\x00\x02[^\x00]{8,}\x00(.*)\z/s;
    $self->{last_plain_len} = defined $plain ? length $plain : undef;

    if ( ( $form->{inputUserName} // '' ) eq $self->{user}
        && defined $plain && $plain eq $self->{password} )
    {
        $self->{sessions} = 1;
    }
    return $self->_ok('<html>redirecting</html>');
}

1;
