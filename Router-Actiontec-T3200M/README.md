# Router::Actiontec::T3200M

Perl module for the home router `cmrouter`, an Actiontec T3200M (firmware 31.164L.22, the Telus box).
It replaces the old `Router/Actiontec.pm`, which targeted an older Actiontec at 192.168.1.254 and had its
login switched off.

Core Perl plus LWP only (`Math::BigInt`, `MIME::Base64`, `LWP::UserAgent`, `HTTP::Cookies`). No CPAN extras.

## What it does

| Call | Needs login | What |
|---|---|---|
| `hosts`, `clients` | no | LAN clients the router knows (`name ip mac medium addressing active`); `clients` gives the `[ip, mac, name]` rows `GetHosts.pm` wants |
| `wan`, `internet_up` | no | WAN link / ISP status, address, gateway, DNS |
| `device` | no | model, firmware, uptime |
| `login`, `logout` | | the router's RSA-encrypted login (`login.cgi`) |
| `reboot(confirm => 1)` | yes | same request as the router's Reboot button; **not yet run against the live box** |
| `wait_until_up` | no | poll until the router answers again |
| `reservations`, `dhcp_range` | yes | the DHCP reservations (`name ip mac`) and the pool they must come from |
| `reserve(mac, ip, confirm => 1)` | yes | add a reservation, as the Advanced Setup page does; checks first, re-reads the list after |
| `unreserve(mac, confirm => 1)` | yes | remove one |

The T3200M embeds its status as JavaScript variables in the home page (`/`), and serves that page without a
login, so the read-only calls need no password. The login matters for the admin pages and for `reboot`.
The password is RSA-encrypted (PKCS#1 v1.5, e = 0x10001) with the key in the login page and posted base64-encoded.

## Credentials

Never in a file or on a command line. `new_from_vault` runs `auth get https cmrouter --with-login`
(output: LOGIN, a tab, the secret) through a pipe. To add the record (hidden prompt):

```bash
auth set https@cmrouter LOGIN
```

## Use

```perl
use Router::Actiontec::T3200M;
my $r = Router::Actiontec::T3200M->new(host => 'cmrouter');   # status only, no login
print $r->internet_up ? "up\n" : "DOWN\n";
printf "%s %s\n", @$_[0,2] for $r->clients;

my $a = Router::Actiontec::T3200M->new_from_vault(host => 'cmrouter')->login;
```

Command line (read-only unless `--yes`; add `--login` to use the vault login):

```bash
perl bin/cmrouter status      # exit status 1 when the internet is down
perl bin/cmrouter hosts
perl bin/cmrouter --login wan
perl bin/cmrouter reservations                              # always logs in (admin page)
perl bin/cmrouter reserve aa:bb:cc:dd:ee:ff 192.168.1.100   # every check, prints what it would do
perl bin/cmrouter --yes reserve aa:bb:cc:dd:ee:ff 192.168.1.100
perl bin/cmrouter --yes unreserve aa:bb:cc:dd:ee:ff
```

`cmrouter` does not resolve on cpbee: use `--host 192.168.1.254 --vault-host cmrouter` there (the address to talk to,
and the name the vault knows the router by).

### DHCP reservations

`reserve` and `unreserve` send the same requests as the router's own page (`POST dhcpdstaticlease.cmd`, `action=add`
with `mac` and `static_ip`, or `action=remove` with `rmLst`, plus the page's `sessionKey`, sent in that order with a
`Referer`; not the page's `needthankyou` field, see Known limits), and refuse what the page's
script refuses: DHCP server off, bad MAC or address, an address outside the pool (192.168.1.64 - 192.168.1.253 here),
a MAC or address already reserved, or an address in use now by a different MAC. Afterwards they read the list again
and fail unless the router really changed. Nothing is sent without `confirm => 1` (CLI: `--yes`); `dry_run => 1`
makes the checks only. MACs may be written `aa:bb:..`, `aa-bb-..` or as twelve hex digits.

Phones that use a private (randomised) Wi-Fi address have a MAC that is stable per network, but changes if the phone's
Wi-Fi setting for that network is reset: the reservation then stops matching.

Documentation: `perldoc lib/Router/Actiontec/T3200M.pm`.

## Tests

```bash
prove -l t        # about 20 s: the fake router decrypts with a pure-Perl RSA
```

They run with no router and no vault: `t/lib/FakeRouter.pm` plays the router (login with real RSA decryption,
sessions, lockout, reboot) using `t/data/home.tmpl`, a trimmed copy of the real home page with invented
hosts and addresses. `t/data/testkey.*` is a throwaway 1024-bit key made for the tests.

## Known limits

* `reboot` follows what the router's own page does (`GET rebootinfo.html` once logged in). Nobody has rebooted
  the live router with it yet.
* `reserve` / `unreserve` were run against the live router (Nov 2026: a throwaway reservation added, listed, removed;
  the list was identical to the snapshot taken before). They deliberately leave out the page's `needthankyou` field:
  with it the router answers "Thank you." and changes nothing.
* Many routers allow only one admin session at a time; a script login may log a browser session out (not checked on this one).
* `advancedsetup_dhcpsettings.html` answers 403 even when logged in; DHCP lease times are not available.
  `hostinfo` (names, addresses, MACs, connected flag) is what the router offers.
* The router lists only clients it has seen on DHCP or ARP; a bridged VM shows under its host's name.
  `GetHosts.pm` keeps its old workaround for that.

## Callers

* `~/user_perl/GetHosts.pm` (used by `~/bin/get_hosts.pl`): ported, no longer uses `Foo_Bar` for the router.
* `~/bin/isinternetup.pl`, `~/bin/landata.pl`: still written for the Zyxel router and were not ported; they need a
  rewrite on `internet_up` / `wan`.
