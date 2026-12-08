package Router::Cpbee;

use strict;
use warnings;

our $VERSION = '0.01';

use Carp qw(croak);
use JSON::PP ();
use MIME::Base64 ();
use Sys::Hostname ();
use IPC::Open2 qw(open2);

=head1 NAME

Router::Cpbee - read the state of cpbee, the Debian box that is the home router

=head1 SYNOPSIS

    use Router::Cpbee;

    my $r = Router::Cpbee->new;               # host 'cpbee', via ssh (or locally on cpbee)
    for my $h ($r->hosts) {
        printf "%-20s %-15s %s\n", $h->{name}, $h->{ip}, $h->{mac};
    }
    print "internet is ", ($r->internet_up ? "up" : "DOWN"), "\n";
    my $wan = $r->wan;                        # ip, gateway, dns, ...
    my @rows = $r->clients;                   # [ip, mac, name], as GetHosts.pm wants
    $r->reserve( mac => 'aa:bb:cc:dd:ee:ff', ip => '192.168.10.20', name => 'printer', confirm => 1 );
    printf "%-15s %s\n", @$_{qw(ip mac)} for $r->reservations;

=head1 DESCRIPTION

cpbee (Debian 13, dnsmasq + nftables + systemd-networkd) routes the home LAN
(C<lan0>, 192.168.10.0/24) to the upstream router on C<wan0>. This module is the
cpbee counterpart of L<Router::Actiontec::T3200M>: same calls, same result shapes,
so a caller can be pointed at either router.

Nothing is installed on cpbee and nothing needs a password. Each call makes one
C<ssh cpbee sh -s> (key login, C<BatchMode>) that feeds a fixed read-only shell
script on stdin and parses what comes back: C<ip -j> output, the dnsmasq lease file
and C<dnsmasq.d> configuration. When the module runs on cpbee itself the script runs
locally instead of through ssh. The script is never built from caller input except
validated interface names and the optional probe target. The only calls that change anything are C<reboot> and,
see L</DHCP RESERVATIONS>, C<reserve> and C<unreserve>; each needs C<confirm =E<gt> 1>.

=head1 CONSTRUCTOR

=head2 new(%args)

C<host> (default C<cpbee>), C<lan> (array ref of LAN interfaces, default
C<['lan0']>), C<wan> (default C<wan0>), C<ssh> (array ref, default
C<['ssh','-o','BatchMode=yes','-o','ConnectTimeout=8']>), C<local> (true to run
the script locally; default: true when this machine's hostname is C<host>),
C<timeout> (seconds, default 30), C<runner> (code ref C<< sub { my ($script) = @_; return $output } >>,
for tests).

For the DHCP reservations (see below): C<dnsmasq_d> (default C</etc/dnsmasq.d>), C<dnsmasq>
(the binary used for C<--test>, default C<dnsmasq>), C<restart> (the command that makes dnsmasq reload,
default C<systemctl restart dnsmasq && sleep 1 && systemctl is-active --quiet dnsmasq>; empty = do not restart),
C<sudo> (array ref: the command that runs a command as root on cpbee, default C<['sudo-mfa', HOST]>, or
C<['sudo-mfa', '--local']> when run on cpbee itself; see L</DHCP RESERVATIONS>) and C<sudo_timeout> (seconds, default 180).

=cut

sub new {
    my ( $class, %a ) = @_;
    my $host = defined $a{host} ? $a{host} : 'cpbee';
    my $self = bless {
        host      => $host,
        lan       => $a{lan} || ['lan0'],
        wan       => defined $a{wan} ? $a{wan} : 'wan0',
        ssh       => $a{ssh} || [ 'ssh', '-o', 'BatchMode=yes', '-o', 'ConnectTimeout=8' ],
        local     => defined $a{local} ? $a{local} : ( _short_hostname() eq $host ? 1 : 0 ),
        timeout   => $a{timeout} || 30,
        runner    => $a{runner},
        dnsmasq_d => defined $a{dnsmasq_d} ? $a{dnsmasq_d} : '/etc/dnsmasq.d',
        dnsmasq   => defined $a{dnsmasq} ? $a{dnsmasq} : 'dnsmasq',
        restart   => defined $a{restart} ? $a{restart} : 'systemctl restart dnsmasq && sleep 1 && systemctl is-active --quiet dnsmasq',
        sudo      => $a{sudo},
        sudo_timeout => $a{sudo_timeout} || 180,
    }, $class;
    $self->{sudo} ||= $self->{local} ? [ 'sudo-mfa', '--local' ] : [ 'sudo-mfa', $host ];
    for my $if ( @{ $self->{lan} }, $self->{wan} ) {
        croak "bad interface name '$if'" unless $if =~ /\A[A-Za-z0-9_.-]{1,15}\z/;
    }
    croak "bad host name '$host'" unless $host =~ /\A[A-Za-z0-9_.-]+\z/;
    # these four end up in shell scripts: no quote, $, ;, | or backtick can get through
    croak "bad dnsmasq_d '$self->{dnsmasq_d}'" unless $self->{dnsmasq_d} =~ m{\A/[A-Za-z0-9_./-]+\z};
    croak "bad dnsmasq '$self->{dnsmasq}'"     unless $self->{dnsmasq} =~ m{\A[A-Za-z0-9_./-]+\z};
    croak "bad restart command"                unless $self->{restart} =~ m{\A[A-Za-z0-9_ ./=&:-]*\z};
    croak "bad sudo command (an array ref of words)"
      unless ref $self->{sudo} eq 'ARRAY' && !grep { !defined $_ || $_ !~ m{\A[A-Za-z0-9_./=\@:-]+\z} } @{ $self->{sudo} };
    return $self;
}

sub _short_hostname { my $h = Sys::Hostname::hostname(); $h =~ s/\..*//; return $h }

# --- running things on cpbee ---------------------------------------------

# Feed a shell script to `sh -s` on cpbee (ssh) or here; return its output.
sub _run {
    my ( $self, $script ) = @_;
    return $self->{runner}->($script) if $self->{runner};
    my @cmd = $self->{local} ? ( 'sh', '-s' ) : ( @{ $self->{ssh} }, $self->{host}, 'sh', '-s' );
    my $pid = open2( my $out, my $in, @cmd );
    my $text = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm $self->{timeout};
        print {$in} $script;
        close $in;
        local $/;
        $text = <$out>;
        alarm 0;
        1;
    };
    my $err = $@;
    alarm 0;
    if ( !$ok ) {
        kill 'TERM', $pid;
        waitpid( $pid, 0 );
        croak "talking to $self->{host} failed: " . ( $err =~ /timeout/ ? "no answer in $self->{timeout}s" : $err );
    }
    close $out;
    waitpid( $pid, 0 );
    $text = '' unless defined $text;
    croak "no output from $self->{host} (is ssh to it working? try: ssh $self->{host} true)"
      if $text eq '';
    return $text;
}

sub _snapshot_script {
    my ($self) = @_;
    my $wan = $self->{wan};
    my $dm  = $self->{dnsmasq_d};
    return <<"SH";
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
echo '=== host';    hostname
echo '=== kernel';  uname -sr
echo '=== now';     date +%s
echo '=== uptime';  cat /proc/uptime
echo '=== load';    cat /proc/loadavg
echo '=== addr';    ip -j -4 addr show
echo '=== link';    ip -j link show
echo '=== route';   ip -j -4 route show default
echo '=== neigh';   ip -j -4 neigh show
echo '=== leases';  cat /var/lib/misc/dnsmasq.leases 2>/dev/null
echo '=== dnsmasq'; cat $dm/*.conf 2>/dev/null
echo '=== reserved'; cat $dm/reservations.conf 2>/dev/null
echo '=== online';  networkctl status $wan --no-pager 2>/dev/null | grep -i 'Online state'
echo '=== end'
SH
}

# Split the snapshot into { section => text }.
sub _sections {
    my ($text) = @_;
    my ( %s, $cur );
    for my $line ( split /\n/, $text ) {
        if ( $line =~ /\A=== (\w+)\s*\z/ ) { $cur = $1; $s{$cur} = ''; next }
        $s{$cur} .= "$line\n" if defined $cur;
    }
    croak "incomplete answer from cpbee (no end marker)" unless exists $s{end};
    return \%s;
}

sub _json {
    my ( $s, $what ) = @_;
    my $d = eval { JSON::PP->new->decode( length $s ? $s : '[]' ) };
    croak "cannot read $what from cpbee: $@" unless $d;
    return $d;
}

=head1 CALLS

All of them take a fresh snapshot (one round trip, well under a second on the LAN).

=head2 snapshot

Returns the parsed state: a hash ref with C<hosts>, C<wan>, C<device>, C<range>, C<lan>, C<reservations>.
See C<parse_snapshot> below.

=head2 hosts

List of hash refs, as in L<Router::Actiontec::T3200M>: C<name>, C<ip>, C<mac>
(lower case), C<medium> (C<Ethernet>), C<addressing> (C<DHCP> for a lease or a
fixed reservation, C<Static> for a device with no lease), C<active> (1 if the
kernel's neighbour table has it now), plus C<lease_expires> (epoch, or undef) and
C<reserved> (1 if it has a C<dhcp-host> line). Sorted by address.
C<< active => 1 >> keeps only the active ones.

=head2 clients

C<[ip, mac, name]> rows of the active hosts.

=head2 wan

C<link> (Up/Down), C<isp_status> (Connected/Disconnected), C<ifname>, C<mac>, C<ip>,
C<netmask>, C<gateway>, C<dns> (upstream resolvers dnsmasq uses), C<lease_secs>,
C<protocol>, C<addressing>.

=head2 internet_up(probe => $host)

True when the WAN link is up, it has an address and a default route, and
systemd-networkd does not say C<offline>. With C<probe> (C<host> or C<host:port>, port default 443, e.g. C<1.1.1.1:443>)
cpbee also makes one TCP connection to it. (Not a ping: the upstream router
drops ICMP echo to the Internet, so a ping would say "down" on a working link.)

=head2 device

C<hostname>, C<model> (C<cpbee>), C<kernel>, C<uptime_secs>, C<load1>, C<load5>, C<load15>.

=cut

sub snapshot {
    my ($self) = @_;
    return parse_snapshot( $self->_run( $self->_snapshot_script ), lan => $self->{lan}, wan => $self->{wan} );
}

sub hosts {
    my ( $self, %o ) = @_;
    my @h = @{ $self->snapshot->{hosts} };
    @h = grep { $_->{active} } @h if $o{active};
    return @h;
}

sub clients { map { [ @$_{qw(ip mac name)} ] } $_[0]->hosts( active => 1 ) }
sub wan     { $_[0]->snapshot->{wan} }
sub device  { $_[0]->snapshot->{device} }

sub internet_up {
    my ( $self, %o ) = @_;
    my $snap = $self->snapshot;
    my $w    = $snap->{wan};
    return 0 unless $w->{link} eq 'Up' && $w->{isp_status} eq 'Connected';
    if ( defined $o{probe} ) {
        croak "bad probe target" unless $o{probe} =~ /\A([A-Za-z0-9_.-]+)(?::(\d{1,5}))?\z/;
        my ( $h, $p ) = ( $1, $2 // 443 );
        # TCP connect, not ping: the upstream router drops ICMP echo to the Internet
        my $out = $self->_run("timeout 5 bash -c 'exec 3<>/dev/tcp/$h/$p' >/dev/null 2>&1 && echo yes || echo no\n");
        return $out =~ /^yes/ ? 1 : 0;
    }
    return 1;
}

# `login` / `logout` exist so a caller can treat both routers alike. cpbee needs
# no login: ssh keys do that. login just proves the box answers.
sub login  { my ($self) = @_; $self->_run("hostname\n"); return $self }
sub logout { $_[0] }

=head2 reboot(confirm => 1)

Reboots cpbee with C<systemctl reboot> as root, through C<sudo-mfa> like the reservations (see
L</DHCP RESERVATIONS>: password from C<~/.mu-tickets>, one-time code from the vault, so the vault must be
unlocked). Refuses without C<< confirm => 1 >>. If C<sudo-mfa> cannot get in the call croaks and nothing
happens. It also takes the whole LAN offline while it reboots. The connection dropping as the box goes down counts
as success, unless C<sudo-mfa> had said it could not log in.

=head2 wait_until_up(timeout => 300, interval => 5)

Polls until cpbee answers again. True if it did.

=cut

sub reboot {
    my ( $self, %o ) = @_;
    croak "reboot needs confirm => 1" unless defined $o{confirm} && $o{confirm} eq '1';
    $self->login;    # croaks if cpbee does not answer: then a dropped connection below really means "going down"
    my $out = eval { $self->_run_root("systemctl reboot 2>&1\n") };
    if ( !defined $out ) {
        die $@ if $@ =~ /no answer in/;    # sudo-mfa hanging is not the machine going down
        return 1;                          # the connection died as the machine went down: expected
    }
    return $self->_root_check( 'the reboot', $out, lost_ok => 1 );
}

sub wait_until_up {
    my ( $self, %o ) = @_;
    my $deadline = time + ( $o{timeout} || 300 );
    my $interval = $o{interval} || 5;
    while (1) {
        return 1 if eval { $self->login; 1 };
        return 0 if time >= $deadline;
        sleep $interval;
    }
}

=head1 DHCP RESERVATIONS

The counterpart of the T3200M's DHCP Reservation page: pin a MAC address to a fixed address (and, on cpbee,
a name that dnsmasq also publishes in DNS). On cpbee that is a C<dhcp-host=MAC,NAME,IP> line.

The reservations this module makes live in their own file, C<reservations.conf> in C<dnsmasq.d>. It never touches
C<leases.conf>, which C<setup-router.sh leases> rewrites from C<middle/devices.txt> on every run. Both files are
read: C<reservations> lists everything dnsmasq has, and C<managed> says whether it is in the file this module
owns (only those can be removed by C<unreserve>).

Reading needs nothing special. Writing needs root, and cpbee's sudo asks for a password and a one-time code, so the
change goes through C<sudo-mfa> (POSIX/net-utils): C<sudo-mfa cpbee sh -c '...'> answers the password from
C<~/.mu-tickets> and the code from the vault, so the vault must be unlocked and the code seed made (see
C<net-utils/README.md>). Each write is one such call, so one code. The whole change is one script, passed
base64-encoded as that command, that appends or removes the line, runs C<dnsmasq --test> on the whole configuration,
and restarts dnsmasq. If the test or the restart fails the old file is put back. If C<sudo-mfa> cannot get in
(locked vault, wrong password, no answer in C<sudo_timeout>) the call croaks with what it said and nothing changes.
Restarting dnsmasq keeps its lease file but drops its cache for a second. Read-only calls and C<--dry-run>
never use sudo.

=head2 reservations

List of hash refs: C<name> (may be empty), C<ip>, C<mac> (lower case), C<managed> (1 if in C<reservations.conf>),
sorted by address.

=head2 dhcp_range

C<{ start, end, enabled }>: the dynamic pool. Reserved addresses must be outside it (the opposite of the
T3200M, which only reserves inside its pool): C<setup-router.sh leases> has the same rule, so a fixed address can never
clash with a dynamically given one.

=head2 reserve(mac =E<gt> $mac, ip =E<gt> $ip, name =E<gt> $name, confirm =E<gt> 1)

Adds a reservation. C<name> is optional (letters, digits and C<->). Refuses, sending nothing, unless C<confirm> is
exactly 1, and when the MAC or address is malformed, the address is not in the LAN, is cpbee itself or the network or
broadcast address, is inside the dynamic pool, the MAC, address or name already has a reservation (in any file), or
the address is in use right now by another MAC. With C<< dry_run =E<gt> 1 >> (and no C<confirm>) it makes all those
checks and changes nothing. C<mac> may be C<aa:bb:..>, C<aa-bb-..> or twelve hex digits. Afterwards it reads
the state again and croaks unless the reservation is there. Returns true.

=head2 unreserve(mac =E<gt> $mac, confirm =E<gt> 1)

Removes the reservation for a MAC. Same C<confirm> and C<dry_run> rules. Croaks if the MAC has none, and if it comes
from another file than C<reservations.conf> (change it where it is made: C<middle/devices.txt>).

=head2 check_reservation($snapshot, mac =E<gt> .., ip =E<gt> .., name =E<gt> ..)

The checks of C<reserve>, as a function on a parsed snapshot. Returns C<< { mac, ip, name } >> normalised, or croaks.

=head2 normalize_mac($text)

C<aa:bb:cc:dd:ee:ff> (lower case) from any of the accepted spellings, or undef.

=cut

sub normalize_mac {
    my ($m) = @_;
    return unless defined $m;
    my $h;
    if    ( $m =~ /\A[0-9a-f]{12}\z/i )                                      { $h = $m }
    elsif ( $m =~ /\A[0-9a-f]{2}([:\-])(?:[0-9a-f]{2}\1){4}[0-9a-f]{2}\z/i ) { ( $h = $m ) =~ s/[:\-]//g }
    else                                                                       { return }
    return join ':', lc($h) =~ /(..)/g;
}

sub reservations { @{ $_[0]->snapshot->{reservations} } }
sub dhcp_range   { $_[0]->snapshot->{range} }

sub check_reservation {
    my ( $snap, %o ) = @_;
    my $mac = normalize_mac( $o{mac} ) // croak "invalid MAC address: " . ( $o{mac} // 'undef' );
    my $ip  = $o{ip};
    my $n   = _ipv4($ip) // croak "invalid IP address: " . ( $ip // 'undef' );
    my $name = $o{name};
    $name = undef if defined $name && !length $name;
    croak "invalid name '$name' (letters, digits and '-', at most 63)"
      if defined $name && $name !~ /\A[A-Za-z0-9][A-Za-z0-9-]{0,62}\z/;

    my $rng = $snap->{range};
    croak "cpbee's dnsmasq has no dhcp-range" unless $rng && $rng->{enabled};
    my $lan = $snap->{lan} or croak "cannot find cpbee's address on the LAN interface";
    my $lanip = _ipv4( $lan->{ip} );
    my $plen  = $lan->{prefixlen};
    croak "cannot read cpbee's LAN address" unless defined $lanip && defined $plen && $plen =~ /\A\d+\z/ && $plen <= 30;
    my $mask  = $plen ? ( 0xFFFFFFFF << ( 32 - $plen ) ) & 0xFFFFFFFF : 0;
    my $net   = $lanip & $mask;
    my $bcast = $net | ( ~$mask & 0xFFFFFFFF );
    croak "$ip is not in the LAN ($lan->{ip}/$plen)" if ( $n & $mask ) != $net;
    croak "$ip is cpbee itself"                       if $n == $lanip;
    croak "$ip is the network or broadcast address"   if $n == $net || $n == $bcast;
    my ( $lo, $hi ) = ( _ipv4( $rng->{start} ), _ipv4( $rng->{end} ) );
    croak "$ip is inside the DHCP pool ($rng->{start} - $rng->{end}); reserve an address outside it"
      if defined $lo && defined $hi && $n >= $lo && $n <= $hi;

    for my $r ( @{ $snap->{reservations} } ) {
        croak "$mac already has a reservation ($r->{ip})" if $r->{mac} eq $mac;
        croak "$ip is already reserved for $r->{mac}"     if $r->{ip} eq $ip;
        croak "the name '$name' is already used by the reservation for $r->{mac}"
          if defined $name && length $r->{name} && lc $r->{name} eq lc $name;
    }
    for my $h ( @{ $snap->{hosts} } ) {
        croak "$ip is in use now by $h->{mac}" . ( length $h->{name} ? " ($h->{name})" : '' )
          . "; reserve it for that MAC, or pick another address"
          if $h->{active} && $h->{ip} eq $ip && $h->{mac} ne $mac;
    }
    return { mac => $mac, ip => $ip, name => $name };
}

sub reserve {
    my ( $self, %o ) = @_;
    croak "reserve needs confirm => 1" unless $o{dry_run} || ( defined $o{confirm} && $o{confirm} eq '1' );
    my $c = check_reservation( $self->snapshot, %o );
    return 1 if $o{dry_run};
    $self->_change( add => $c );
    my ($got) = grep { $_->{mac} eq $c->{mac} } $self->reservations;
    croak "cpbee accepted the change but $c->{mac} is not in its reservations" unless $got;
    croak "cpbee reserved $c->{mac} as $got->{ip}, not $c->{ip}" unless $got->{ip} eq $c->{ip};
    return 1;
}

sub unreserve {
    my ( $self, %o ) = @_;
    croak "unreserve needs confirm => 1" unless $o{dry_run} || ( defined $o{confirm} && $o{confirm} eq '1' );
    my $mac = normalize_mac( $o{mac} ) // croak "invalid MAC address: " . ( $o{mac} // 'undef' );
    my ($r) = grep { $_->{mac} eq $mac } $self->reservations;
    croak "$mac has no reservation" unless $r;
    croak "the reservation for $mac is not in reservations.conf (it comes from another dnsmasq.d file, "
      . "e.g. setup-router.sh leases / middle/devices.txt): remove it where it is made"
      unless $r->{managed};
    return 1 if $o{dry_run};
    $self->_change( remove => { mac => $mac } );
    croak "cpbee accepted the change but $mac is still in its reservations"
      if grep { $_->{mac} eq $mac } $self->reservations;
    return 1;
}

# The one script that writes. It runs as root through `sudo-mfa HOST sh -c 'echo BASE64 | base64 -d | sh; echo "rc=$?"'`
# (sudo-mfa's pty cannot take a script on stdin, and base64 keeps the quoting trivial). Only validated values (MAC,
# IPv4, name) and the settings checked in new() are put into it.
my $CHANGE_BODY = <<'SH';
export LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin
d='@DIR@'; f="$d/reservations.conf"
[ -d "$d" ] || { echo "no such directory: $d"; exit 3; }
t=$(mktemp -d) || { echo "mktemp failed"; exit 3; }
trap 'rm -rf "$t"' EXIT
had=0; [ -f "$f" ] && had=1
if [ $had = 1 ]; then
  cp -p "$f" "$t/orig" && cp "$f" "$t/new" || { echo "cannot read $f"; exit 3; }
else
  printf '%s\n' '# managed by Router::Cpbee (cpbee-router reserve / unreserve); setup-router.sh leases has its own file' > "$t/new"
fi
@EDIT@
cat "$t/new" > "$f" || { echo "cannot write $f"; exit 3; }
restore() { if [ $had = 1 ]; then cat "$t/orig" > "$f"; else rm -f "$f"; fi; }
if ! out=$('@DNSMASQ@' --test 2>&1); then restore; echo "dnsmasq rejected the change, old file put back: $out"; exit 4; fi
@RESTART@
echo ok
SH

sub _change {
    my ( $self, $action, $c ) = @_;
    my $edit;
    if ( $action eq 'add' ) {
        my $line = join ',', "dhcp-host=$c->{mac}", ( defined $c->{name} ? $c->{name} : () ), $c->{ip};
        $edit = "printf '%s\\n' '$line' >> \"\$t/new\"";
    }
    elsif ( $action eq 'remove' ) {
        $edit = "[ \$had = 1 ] || { echo \"no \$f\"; exit 3; }\n"
          . "grep -vi '^dhcp-host=$c->{mac},' \"\$t/orig\" > \"\$t/new\"; [ \$? -le 1 ] || { echo \"grep failed\"; exit 3; }";
    }
    else { croak "bad action '$action'" }
    my $rs = $self->{restart};
    my $restart =
      $rs
      ? "if ! { $rs ; } >/dev/null 2>&1; then restore; { $rs ; } >/dev/null 2>&1; "
      . "echo \"dnsmasq did not restart with the change, old file put back\"; exit 5; fi"
      : 'echo "dnsmasq not restarted: the change applies at its next restart"';
    my %fill = ( DIR => $self->{dnsmasq_d}, EDIT => $edit, DNSMASQ => $self->{dnsmasq}, RESTART => $restart );
    ( my $body = $CHANGE_BODY ) =~ s/\@(DIR|EDIT|DNSMASQ|RESTART)\@/$fill{$1}/g;
    return $self->_root_check( 'the change', $self->_run_root($body) );
}

# What sudo-mfa says when it could not get in (see net-login), as opposed to what the script or a dropped connection says.
my $SUDO_FAILED = qr/login failed|password rejected|code rejected|giving up|no new \d+-digit code|no one-time code|no entry for|no password given|not in the sudoers|may not run sudo|a password is required|a terminal is required|permission denied|timed out/i;    # allowlist secret

# Make sense of what _run_root returned: true when the script said rc=0, else croak with what was said.
# lost_ok: no rc at all is also fine unless sudo-mfa said it could not log in (the machine went down under us, as it does on a reboot).
sub _root_check {
    my ( $self, $what, $out, %o ) = @_;
    $out =~ s/\r//g;
    # the last rc=N counts; ssh may print more after it ("Connection to cpbee closed.")
    my ( $why, $rc ) = $out =~ /\A(.*?)\s*\brc=(\d+)(?!.*\brc=\d)/s ? ( $1, $2 ) : ( $out, undef );
    return 1 if defined $rc && $rc == 0;
    # sudo-mfa shows its prompts and its own messages in the output: keep what is left once the prompts are gone
    # (a prompt has no newline after it, so sudo-mfa's own message often follows it on the same line: cut the prompt, keep the rest)
    $why =~ s/\[sudo\] password for [^\n:]*: ?//gi;    # allowlist secret
    $why =~ s/(?:verification code|token)[^\n:]*: ?//gi;
    $why = join ' ', grep { /\S/ } split /\n/, $why;
    return 1 if !defined $rc && $o{lost_ok} && $why !~ $SUDO_FAILED;
    $why .= ( length $why ? '; ' : '' ) . "no answer from the script, so nothing is known to have changed" unless defined $rc;
    $why .= "; check that this works: " . join( ' ', @{ $self->{sudo} } ) . " true"
      if !defined $rc || $why =~ $SUDO_FAILED || $why =~ /vault|ticket/i;
    croak "$self->{host} refused $what ($why)";
}

# Run a script as root on cpbee, by way of sudo-mfa (or whatever `sudo` names); returns its output, which has rc=N in it (ssh may add a line after).
sub _run_root {
    my ( $self, $body ) = @_;
    my $b64 = MIME::Base64::encode_base64( $body, '' );
    my $inner = qq{echo $b64 | base64 -d | sh; echo "rc=\$?"};
    # remote: ssh hands the words to cpbee's shell as one string, so the script word needs its own quotes; local: it is exec'd as it is
    my @cmd = ( @{ $self->{sudo} }, 'sh', '-c', $self->{local} ? $inner : "'$inner'" );
    my $pid = open( my $fh, '-|', @cmd ) or croak "cannot run $cmd[0]: $!";    # stdin stays the terminal: sudo-mfa may ask there
    my $text = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "timeout\n" };
        alarm $self->{sudo_timeout};
        local $/;
        $text = <$fh>;
        alarm 0;
        1;
    };
    my $err = $@;
    alarm 0;
    if ( !$ok ) {
        kill 'TERM', $pid;
        close $fh;
        croak "talking to $self->{host} failed: " . ( $err =~ /timeout/ ? "no answer in $self->{sudo_timeout}s" : $err );
    }
    close $fh;
    return defined $text ? $text : '';
}

=head1 PARSING (usable without cpbee)

=head2 parse_snapshot($text, lan => [...], wan => 'wan0')

Parses the script output into C<{hosts, wan, device}>. Croaks on a truncated answer.

=cut

sub parse_snapshot {
    my ( $text, %o ) = @_;
    my @lan = @{ $o{lan} || ['lan0'] };
    my $wan = defined $o{wan} ? $o{wan} : 'wan0';
    my $s   = _sections($text);
    chomp( my $now = $s->{now} // '' );
    $now = time unless $now =~ /\A\d+\z/;

    # ---- device
    my ( $up ) = ( $s->{uptime} // '' ) =~ /\A(\d+(?:\.\d+)?)/;
    my ( $l1, $l5, $l15 ) = ( $s->{load} // '' ) =~ /\A(\S+)\s+(\S+)\s+(\S+)/;
    my %dev = (
        hostname     => _line( $s->{host} ),
        model        => 'cpbee',
        kernel       => _line( $s->{kernel} ),
        uptime_secs  => defined $up ? int($up) : undef,
        load1 => $l1, load5 => $l5, load15 => $l15,
    );

    # ---- wan
    my $addrs = _json( $s->{addr},  'addresses' );
    my $links = _json( $s->{link},  'links' );
    my $route = _json( $s->{route}, 'routes' );
    my ($if)  = grep { $_->{ifname} eq $wan } @$addrs;
    my ($a4)  = $if ? grep { ( $_->{family} // '' ) eq 'inet' } @{ $if->{addr_info} || [] } : ();
    my ($def) = grep { ( $_->{dev} // '' ) eq $wan && ( $_->{dst} // '' ) eq 'default' } @$route;
    my ($online) = ( $s->{online} // '' ) =~ /Online state:\s*(\w+)/i;
    my $link = ( $if && ( $if->{operstate} // '' ) eq 'UP' ) ? 'Up' : 'Down';
    my $has_ip = $a4 && $a4->{local} ? 1 : 0;
    my $connected = ( $link eq 'Up' && $has_ip && $def && $def->{gateway}
          && !( defined $online && lc $online eq 'offline' ) ) ? 1 : 0;

    my @dns;
    for my $l ( split /\n/, $s->{dnsmasq} // '' ) {
        push @dns, $1 if $l =~ /\A\s*server=(\d+\.\d+\.\d+\.\d+)\s*\z/;
    }
    my %wan = (
        link       => $link,
        isp_status => $connected ? 'Connected' : 'Disconnected',
        ifname     => $wan,
        mac        => ( map { lc( $_->{address} // '' ) } grep { $_->{ifname} eq $wan } @$links )[0] // '',
        ip         => $has_ip ? $a4->{local} : '',
        netmask    => $has_ip ? _netmask( $a4->{prefixlen} ) : '',
        gateway    => $def ? ( $def->{gateway} // '' ) : '',
        dns        => \@dns,
        lease_secs => ( $a4 && $a4->{dynamic} && defined $a4->{valid_life_time} && $a4->{valid_life_time} < 4294967295 ) ? $a4->{valid_life_time} : '',
        protocol   => $def ? ( $def->{protocol} // '' ) : '',
        addressing => ( $a4 && $a4->{dynamic} ) ? 'DHCP' : 'Static',
    );

    # ---- hosts: reservations, leases, neighbours; merged by MAC
    my ( %h, @res );
    my %mine = map { ( lc($_) => 1 ) } ( $s->{reserved} // '' ) =~ /^\s*dhcp-host=([0-9a-f]{2}(?::[0-9a-f]{2}){5})\b/gim;
    for my $l ( split /\n/, $s->{dnsmasq} // '' ) {
        next unless $l =~ /\A\s*dhcp-host=(.+?)\s*\z/;
        my ( $mac, $ip, $name );
        for my $f ( split /,/, $1 ) {
            if    ( $f =~ /\A([0-9a-f]{2}(?::[0-9a-f]{2}){5})\z/i ) { $mac  = lc $1 }
            elsif ( $f =~ /\A(\d+\.\d+\.\d+\.\d+)\z/ )              { $ip   = $1 }
            elsif ( $f =~ /\A[A-Za-z0-9][A-Za-z0-9_-]*\z/ && $f !~ /\A(?:infinite|ignore)\z/ ) { $name //= $f }
        }
        next unless $mac;
        $h{$mac} = { %{ $h{$mac} || {} }, mac => $mac, reserved => 1,
                     ( defined $ip ? ( ip => $ip ) : () ), ( defined $name ? ( rname => $name ) : () ) };
        push @res, { name => $name // '', ip => $ip, mac => $mac, managed => $mine{$mac} ? 1 : 0 } if defined $ip;
    }
    for my $l ( split /\n/, $s->{leases} // '' ) {
        my ( $exp, $mac, $ip, $name ) = split ' ', $l;
        next unless defined $ip && $mac =~ /:/;
        $mac = lc $mac;
        $h{$mac} = { %{ $h{$mac} || {} }, mac => $mac, ip => $ip, lease_expires => $exp + 0,
                     ( defined $name && $name ne '*' ? ( lname => $name ) : () ),
                     lease => 1 };
    }
    my %lan = map { $_ => 1 } @lan;
    for my $n ( @{ _json( $s->{neigh}, 'neighbours' ) } ) {
        next unless $lan{ $n->{dev} // '' };
        next unless $n->{lladdr} && $n->{dst} && $n->{dst} !~ /\A169\.254\./;
        my %st = map { $_ => 1 } @{ $n->{state} || [] };
        next if $st{FAILED} || $st{INCOMPLETE};
        my $mac = lc $n->{lladdr};
        my $e   = $h{$mac} ||= { mac => $mac, ip => $n->{dst} };
        $e->{seen} = 1;
        $e->{ip} = $n->{dst} unless $e->{lease} || defined $e->{ip};
    }
    my @hosts;
    for my $e ( values %h ) {
        next unless defined $e->{ip};
        push @hosts,
          {
            name          => $e->{rname} // $e->{lname} // '',
            ip            => $e->{ip},
            mac           => $e->{mac},
            medium        => 'Ethernet',
            addressing    => ( $e->{lease} || $e->{reserved} ) ? 'DHCP' : 'Static',
            active        => $e->{seen} ? 1 : 0,
            lease_expires => $e->{lease_expires},
            reserved      => $e->{reserved} ? 1 : 0,
          };
    }
    @hosts = sort { _ipnum( $a->{ip} ) <=> _ipnum( $b->{ip} ) } @hosts;
    @res   = sort { _ipnum( $a->{ip} ) <=> _ipnum( $b->{ip} ) } @res;

    # ---- the DHCP pool, and cpbee's own address on the LAN (what a new reservation has to fit)
    my %range = ( start => '', end => '', enabled => 0 );
    for my $l ( split /\n/, $s->{dnsmasq} // '' ) {
        next unless $l =~ /\A\s*dhcp-range=(.+?)\s*\z/;
        my @f = grep { !/\A(?:tag|set):/ } split /,/, $1;
        next unless @f >= 2 && defined _ipv4( $f[0] ) && defined _ipv4( $f[1] );
        %range = ( start => $f[0], end => $f[1], enabled => 1 );
        last;
    }
    my $lan;
    for my $name (@lan) {
        my ($lif) = grep { $_->{ifname} eq $name } @$addrs or next;
        my ($l4)  = grep { ( $_->{family} // '' ) eq 'inet' && $_->{local} } @{ $lif->{addr_info} || [] } or next;
        $lan = { ifname => $name, ip => $l4->{local}, prefixlen => $l4->{prefixlen} };
        last;
    }

    return { hosts => \@hosts, wan => \%wan, device => \%dev, now => $now,
             range => \%range, lan => $lan, reservations => \@res };
}

sub _line { my ($t) = @_; $t = '' unless defined $t; $t =~ s/\s+\z//; return $t }

sub _ipnum { my @o = split /\./, $_[0]; return ( ( $o[0] * 256 + $o[1] ) * 256 + $o[2] ) * 256 + $o[3] }

# dotted quad -> number, or undef when it is not an IPv4 address
sub _ipv4 {
    my ($ip) = @_;
    return unless defined $ip;
    my @o = $ip =~ /\A(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})\z/ or return;
    return if grep { $_ > 255 } @o;
    return _ipnum($ip);
}

sub _netmask {
    my ($p) = @_;
    return '' unless defined $p && $p =~ /\A\d+\z/ && $p <= 32;
    my $m = $p ? ( 0xFFFFFFFF << ( 32 - $p ) ) & 0xFFFFFFFF : 0;
    return join '.', unpack( 'C4', pack( 'N', $m ) );
}

=head1 AUTHOR

Chris Pollitt. Part of the Misc repository.

=cut

1;
