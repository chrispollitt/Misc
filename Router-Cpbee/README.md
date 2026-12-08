# Router::Cpbee

Perl module for **cpbee**, the Debian 13 box that routes the home LAN (`lan0`, 192.168.10.0/24) to the upstream
router on `wan0` (dnsmasq + nftables + systemd-networkd; set up by `POSIX/cmpi-router/bin/setup-router.sh`).
It is the sibling of [`Router::Actiontec::T3200M`](../Router-Actiontec-T3200M): the same calls and result shapes,
so a script can be pointed at either router.

Core Perl only (`JSON::PP`, `IPC::Open2`). Nothing is installed on cpbee and no password is involved. Reading is
read-only; the only changes are `reboot` and the DHCP reservations below, each behind `confirm => 1`.

## How it works

Each call runs one fixed, read-only shell script on cpbee through `ssh cpbee sh -s` (key login, `BatchMode`)
and parses the output: `ip -j` addresses, links, routes and neighbours, `/var/lib/misc/dnsmasq.leases`,
`/etc/dnsmasq.d/*.conf` (the `dhcp-host=` reservations and `server=` resolvers), `networkctl` online state,
uptime and load. On cpbee itself the script runs locally. About 0.5 s per call.

| Call | What |
|---|---|
| `hosts(active => 0/1)`, `clients` | LAN devices merged by MAC from reservations, leases and the neighbour table: `name ip mac medium addressing active lease_expires reserved`. `clients` = `[ip, mac, name]` rows of the active ones (what `GetHosts.pm` wants) |
| `wan` | `link isp_status ifname mac ip netmask gateway dns lease_secs protocol addressing` |
| `internet_up(probe => 'host[:port]')` | link up + address + default route + networkd not `offline`; with `probe`, also one TCP connect from cpbee |
| `device` | `hostname model kernel uptime_secs load1 load5 load15` |
| `login`, `logout` | reachability check / no-op (kept for parity with the T3200M module) |
| `reboot(confirm => 1)`, `wait_until_up` | `systemctl reboot` as root through `sudo-mfa cpbee` (the vault must be unlocked; see DHCP reservations below); **not run live**. If `sudo-mfa` cannot get in it croaks and nothing happens; the connection dropping as the box goes down counts as success. It takes the whole LAN offline |

## DHCP reservations

cpbee is a Debian box, so a "reservation" is a dnsmasq `dhcp-host=MAC,NAME,IP` line. Two files hold them in `/etc/dnsmasq.d`:

* `leases.conf`: written by `setup-router.sh leases` from `middle/devices.txt` (in `POSIX/cmpi-router`), and rewritten on every run.
* `reservations.conf`: written by this module. `setup-router.sh` never touches it, so the two do not overwrite each other.

| Call | What |
|---|---|
| `reservations` | all `dhcp-host` lines with an address, from both files: `name ip mac managed` (`managed` = in `reservations.conf`) |
| `dhcp_range` | `start end enabled`: the dynamic pool |
| `reserve(mac, ip, name, confirm => 1)` | adds a line; `dry_run => 1` makes the checks only |
| `unreserve(mac, confirm => 1)` | removes it; only lines in `reservations.conf` (a `leases.conf` one is changed in `devices.txt`) |

Checks, as in the T3200M module (which only differs by the pool rule): MAC and address well formed; address in the LAN, not cpbee
itself, not network/broadcast; MAC, address and name not already reserved (in either file); address not in use by another MAC now.
Unlike the T3200M the address must be **outside** the dynamic pool, as in `setup-router.sh leases`.

Writing is one script, run as root on cpbee through **`sudo-mfa cpbee`** (`POSIX/net-utils`): cpbee's sudo wants a password and a one-time
code, and `sudo-mfa` answers both (password from `~/.mu-tickets`, code from the vault, so the vault must be unlocked). The script goes over as
`sudo-mfa cpbee sh -c 'echo BASE64 | base64 -d | sh; echo "rc=$?"'`, so each change costs one code. It edits the file, runs
`dnsmasq --test` on the whole configuration and restarts dnsmasq, and puts the old file back if either fails. If `sudo-mfa` cannot get in
(vault locked, wrong password, no answer in 180 s) the call croaks with what it said and nothing has changed; try `sudo-mfa cpbee true` first.
Run on cpbee itself it uses `sudo-mfa --local`. Reads and dry runs never need sudo. Hosts pick up the address when they next renew or reconnect.

`setup-router.sh leases` refuses a `devices.txt` line whose MAC, address or name is already in `reservations.conf`, before it writes anything
(dnsmasq would otherwise fail to restart on the duplicate).

```bash
perl bin/cpbee-router reservations
perl bin/cpbee-router reserve 02:00:00:00:10:bb 192.168.10.20 printer2          # checks only
perl bin/cpbee-router --yes reserve 02:00:00:00:10:bb 192.168.10.20 printer2    # does it
perl bin/cpbee-router --yes unreserve 02:00:00:00:10:bb
```

An `active` host is one the kernel has in its neighbour table now (not `FAILED`/`INCOMPLETE`); a lease alone
does not make a host active, because dnsmasq keeps leases for 12 h after a device leaves.

## Why the probe is TCP, not ping

The upstream router (the Actiontec) drops ICMP echo to the Internet, so `ping 1.1.1.1` from cpbee fails while the
link works fine. `internet_up(probe => '1.1.1.1:443')` makes a TCP connection instead.

## Use

```perl
use Router::Cpbee;
my $r = Router::Cpbee->new;                       # host 'cpbee'
print $r->internet_up(probe => '1.1.1.1:443') ? "up\n" : "DOWN\n";
printf "%-15s %s\n", @$_[0,2] for $r->clients;
```

```bash
perl bin/cpbee-router status          # exit 1 when down; probes 1.1.1.1:443 (--probe H:P, --no-probe)
perl bin/cpbee-router hosts
perl bin/cpbee-router wan
perl bin/cpbee-router device
```

Documentation: `perldoc lib/Router/Cpbee.pm`.

## Tests

```bash
prove -l t        # a few seconds, no cpbee needed
```

`t/data/snapshot.txt` is a recorded-shape snapshot with invented MACs and documentation addresses.
`t/lib/fake_ssh.pl` stands in for `ssh cpbee sh -s`, so the real pipe code runs in the tests, including ssh
down and a timeout. `t/lib/fake_sudo_mfa.pl` stands in for `sudo-mfa cpbee` (sudo-mfa not getting in, the box refusing, the connection dropping
during a reboot, sudo-mfa hanging); `t/03-reserve.t` runs the real write script with `sh` against a temporary `dnsmasq.d`.

## Limits

* Only IPv4 and the interfaces `lan0` / `wan0` by default (`new(lan => [...], wan => '...')` to change).
* Wi-Fi devices behind a switch show as `Ethernet`; the module has no way to tell.
* The `vaxtap` / `vr180` interfaces are not part of `lan` and their hosts are not listed.
