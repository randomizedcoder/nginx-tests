#!/usr/bin/perl

# (C) Dave Seddon

# Tests for http proxy cache, millisecond freshness: a fill through two
# caches, an edge in front of a shield in front of the origin.  Each cache
# adds its whole request delay to the Age-Ms it received, so the shield's
# delay, which is inside the edge's, is counted at both.  The age is
# overstated, never understated.  The Date of the origin is not used.

###############################################################################

use warnings;
use strict;

use Test::More;

use Time::HiRes qw/ sleep time /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

# Each row is one request through "via": "edge" goes edge, shield, origin,
# and "legacy" goes through an edge configured for a legacy boundary, then a
# cache without fine time, then the shield.  A row with fill "last" makes no
# request and checks the response of the row before it.
#
# The origin answers after "delay" ms with Cache-Control
# "max-age=<base>, max-age-ms=<ms>" and a Date "date" seconds from now, or
# none.
#
# expected: cache and fine are X-Cache and X-Fine of the edge response, or
# undef for absent.  age_ms and shield_age_ms are [least, most] for the
# Age-Ms sent by the edge and by the shield, most undef for no upper bound,
# and age_ms undef where the edge sends none.  steps are later requests,
# each [seconds to wait, result]: "HIT"; "fresh", a HIT unless the time
# since the fill exceeds what the edge's Age-Ms left of the lifetime; or
# "stale", anything but a HIT.
#
# Timing allows for a loaded machine: lower bounds are the ones that
# matter, and the upper bounds are far from the measured values.

my @cases = (
    { description => 'shield, origin delay 100 ms',
      tags => ['24:positive'],
      via => 'edge', fill => 'new', delay => 100, date => 0,
      ms => 1000, base => 0,
      expected => { cache => 'MISS', fine => 'used',
                    shield_age_ms => [100, 199], steps => [] } },
    { description => 'edge behind the shield, same fill: delay counted twice',
      tags => ['24:positive'],
      via => 'edge', fill => 'last',
      expected => { age_ms => [200, undef], steps => [] } },
    { description => 'Date an hour behind: the edge reuses within lifetime',
      tags => ['23:positive'],
      via => 'edge', fill => 'new', delay => 0, date => -3600,
      ms => 500, base => 0,
      expected => { cache => 'MISS', fine => 'used', age_ms => [0, 499],
                    steps => [[0, 'fresh']] } },
    { description => 'Date an hour ahead: the edge reuses within lifetime',
      tags => ['23:positive'],
      via => 'edge', fill => 'new', delay => 0, date => 3600,
      ms => 500, base => 0,
      expected => { cache => 'MISS', fine => 'used', age_ms => [0, 499],
                    steps => [[0, 'fresh']] } },
    { description => 'lifetime 300 ms: reused under 100 ms, then refetched',
      tags => ['24:boundary'],
      via => 'edge', fill => 'new', delay => 100, date => 0,
      ms => 300, base => 0,
      expected => { cache => 'MISS', fine => 'used', age_ms => [200, undef],
                    steps => [[0, 'fresh'], [0.1, 'stale']] } },
    { description => 'lifetime below the counted edge age: not reused',
      tags => ['24:boundary'],
      via => 'edge', fill => 'new', delay => 100, date => 0,
      ms => 150, base => 0,
      expected => { cache => 'MISS', fine => 'used', age_ms => [200, undef],
                    steps => [[0, 'stale']] } },
    { description => 'legacy cache in the middle: base used, no Age-Ms',
      tags => ['24:negative'],
      via => 'legacy', fill => 'new', delay => 0, date => 0,
      ms => 300, base => 2,
      expected => { cache => 'MISS', fine => undef, age_ms => undef,
                    steps => [[0.5, 'HIT']] } },
    { description => 'origin sends no Date: fine age as with one',
      tags => ['23:corner'],
      via => 'edge', fill => 'new', delay => 100, date => 'none',
      ms => 1000, base => 0,
      expected => { cache => 'MISS', fine => 'used', age_ms => [200, undef],
                    shield_age_ms => [100, 199], steps => [[0, 'fresh']] } },
);

my $t = Test::Nginx->new()->has(qw/http proxy cache/);

$t->write_file_expand('nginx.conf', <<'CONF');
%%TEST_GLOBALS%%
daemon off;
events {}
http {
    %%TEST_GLOBALS_HTTP%%
    proxy_cache_path %%TESTDIR%%/edge keys_zone=edge:1m;
    proxy_cache_path %%TESTDIR%%/shield keys_zone=shield:1m;
    proxy_cache_path %%TESTDIR%%/boundary keys_zone=boundary:1m;
    proxy_cache_path %%TESTDIR%%/legacy keys_zone=legacy:1m;
    proxy_hide_header X-Cache;
    proxy_hide_header X-Fine;
    add_header X-Cache $upstream_cache_status always;
    add_header X-Fine $upstream_cache_fine_status always;

    log_format age '$uri $arg_k $sent_http_age_ms';

    # The edge.

    server {
        listen 127.0.0.1:8080;

        location /edge/ {
            proxy_pass http://127.0.0.1:8082/shield/;
            proxy_cache edge;
            proxy_cache_fine_time trusted;
            proxy_cache_fine_age_header on;
        }

        # Behind a cache that may replay an old Age-Ms: whole seconds only.
        # proxy_hide_header here replaces the list inherited from http.
        location /legacy/ {
            proxy_pass http://127.0.0.1:8082/legacy/;
            proxy_cache boundary;
            proxy_hide_header Age-Ms;
            proxy_hide_header X-Cache;
            proxy_hide_header X-Fine;
        }
    }

    # The shield, and a cache without fine time in front of it.

    server {
        listen 127.0.0.1:8082;
        access_log %%TESTDIR%%/shield.log age;

        location /shield/ {
            proxy_pass http://127.0.0.1:8081/;
            proxy_cache shield;
            proxy_cache_fine_time origin;
            proxy_cache_fine_age_header on;
            proxy_pass_header Date;
        }

        location /legacy/ {
            proxy_pass http://127.0.0.1:8082/shield/;
            proxy_cache legacy;
        }
    }
}
CONF

$t->run_daemon(\&origin);
$t->try_run('no proxy_cache_fine_time');

my $rows = 0;
for my $case (@cases) {
    my $expected = $case->{expected};
    $rows += 2 if $case->{fill} eq 'new';
    $rows += exists $expected->{age_ms};
    $rows += exists $expected->{shield_age_ms};
    $rows += @{ $expected->{steps} };
}
$t->plan($rows);

$t->waitforsocket('127.0.0.1:' . port(8081));

###############################################################################

sub field {
    my ($response, $name) = @_;
    return $response =~ /^\Q$name\E: (.*?)\r?$/mi ? $1 : undef;
}

sub within {
    my ($value, $range) = @_;
    my ($least, $most) = @$range;
    return defined $value && $value =~ /^\d+$/ && $value >= $least
        && (!defined $most || $value <= $most);
}

# The Age-Ms the shield sent for a key, from its access log.  The line is
# written when the shield's request ends, which can be just after the edge
# has answered.

my $shield_log = $t->testdir() . '/shield.log';

sub shield_age_ms {
    my ($key) = @_;

    for (1 .. 50) {
        if (open my $in, '<', $shield_log) {
            for (<$in>) {
                return $1 if m{^/shield/\S* \Q$key\E (\S+)$};
            }
        }
        sleep 0.02;
    }

    return undef;
}

my ($key, $response, $filled) = (0);

for my $case (@cases) {
    my $expected = $case->{expected};
    my $description = $case->{description};

    if ($case->{fill} eq 'new') {
        $key++;
        $case->{uri} = "/$case->{via}/d?k=$key&delay=$case->{delay}"
            . "&date=$case->{date}&ms=$case->{ms}&base=$case->{base}";
        $response = http_get($case->{uri});
        $filled = time();

        is(field($response, 'X-Cache'), $expected->{cache},
            "$description: fill");
        is(field($response, 'X-Fine'), $expected->{fine},
            "$description: fine status");
    }

    my $age_ms = field($response, 'Age-Ms');
    note("$description: edge Age-Ms " . ($age_ms // 'absent'));

    if (exists $expected->{age_ms}) {
        if (defined $expected->{age_ms}) {
            ok(within($age_ms, $expected->{age_ms}), "$description: Age-Ms")
                or diag('Age-Ms ' . ($age_ms // 'absent'));

        } else {
            is($age_ms, undef, "$description: no Age-Ms");
        }
    }

    if (exists $expected->{shield_age_ms}) {
        my $shield = shield_age_ms($key);
        note("$description: shield Age-Ms " . ($shield // 'absent'));
        ok(within($shield, $expected->{shield_age_ms}),
            "$description: shield Age-Ms")
            or diag('shield Age-Ms ' . ($shield // 'absent'));
    }

    for my $step (@{ $expected->{steps} }) {
        my ($wait, $result) = @$step;

        sleep $wait;
        my $before = time();
        my $cache = field(http_get($case->{uri}), 'X-Cache') // 'none';

        # The time is taken before the request and the Age-Ms after the
        # edge answered, so the time left is overstated, never the age.
        my $left = $case->{ms} - ($age_ms // 0)
            - ($before - $filled) * 1000;

        if ($result eq 'fresh') {
            ok($cache eq 'HIT' || $left <= 0, "$description: reused")
                or diag("$cache with $left ms left");

        } elsif ($result eq 'stale') {
            isnt($cache, 'HIT', "$description: not reused");

        } else {
            is($cache, $result, "$description: $result after $wait s");
        }
    }
}

###############################################################################

# An IMF-fixdate, without the locale that strftime would use.

sub http_date {
    my @t = gmtime(shift);
    return sprintf('%s, %02d %s %04d %02d:%02d:%02d GMT',
        (qw/Sun Mon Tue Wed Thu Fri Sat/)[$t[6]], $t[3],
        (qw/Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec/)[$t[4]],
        $t[5] + 1900, $t[2], $t[1], $t[0]);
}

sub origin {
    my $server = IO::Socket::INET->new(
        Proto => 'tcp',
        LocalAddr => '127.0.0.1:' . port(8081),
        Listen => 16,
        Reuse => 1
    )
        or die "Can't create listening socket: $!\n";

    while (my $client = $server->accept()) {
        $client->autoflush(1);

        my $uri = '';
        while (<$client>) {
            $uri = $1 if /^GET (\S+) HTTP/;
            last if /^\x0d?\x0a?$/;
        }
        next unless $uri;

        my %arg = $uri =~ /[?&](\w+)=([^&]*)/g;

        sleep($arg{delay} / 1000) if $arg{delay};

        my $date = $arg{date} eq 'none' ? ''
            : 'Date: ' . http_date(time() + $arg{date}) . "\x0d\x0a";

        my $body = 'manifest';
        print $client "HTTP/1.1 200 OK\x0d\x0a" . $date
            . "Cache-Control: max-age=$arg{base}, max-age-ms=$arg{ms}\x0d\x0a"
            . "Content-Length: " . length($body) . "\x0d\x0a"
            . "Connection: close\x0d\x0a\x0d\x0a$body";
        close $client;
    }
}

###############################################################################
