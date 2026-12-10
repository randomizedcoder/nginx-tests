#!/usr/bin/perl

# (C) Dave Seddon

# Tests for http proxy cache, millisecond freshness: cache_fine_jitter,
# which sends each response a millisecond lifetime moved by a random
# amount within a percentage, so that the caches downstream do not all
# revalidate at the same instant.

###############################################################################

use warnings;
use strict;

use Test::More;

use Time::HiRes qw/ sleep /;

BEGIN { use FindBin; chdir($FindBin::Bin); }

use lib 'lib';
use Test::Nginx;

###############################################################################

select STDERR; $| = 1;
select STDOUT; $| = 1;

my $long = 'max-age=0, max-age-ms=60000';
my $requests = 40;

# Each row is $requests requests for one URI, all answered from one stored
# response unless the row is for the origin itself.  In expected:
#
#   within   every max-age-ms sent is inside these bounds
#   spread   some value is below the first and some above the second, which
#            fixed or unvaried values cannot be
#   line     the whole Cache-Control field of every response, when it is
#            to be the one received
#   base     the max-age argument of every response
#   status   the status of every response (200 unless given)
#   window   stale-while-revalidate-ms is this many times max-age-ms,
#            to within the rounding of two integers
#   ages     Age is 0 and Age-Ms is a small number, in every response

my @rows = (
    { description => 'cache hits at 10% are lowered by different amounts',
      tags => ['20:positive'], uri => '/down/a.txt',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '0', ages => 1 } },
    { description => '304s at 10% are lowered by different amounts',
      tags => ['20:positive'], uri => '/validated/a.txt', conditional => 1,
      expected => { status => 304, within => [54000, 60000],
                    spread => [56000, 58000], base => '60' } },
    { description => 'both ways at 10% gives values on each side',
      tags => ['20:positive'], uri => '/both/a.txt',
      expected => { within => [54000, 66000], spread => [58000, 62000],
                    base => '0' } },
    { description => 'a stale window moves with the lifetime',
      tags => ['20:positive'], uri => '/window/a.txt',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    window => 2 } },
    { description => 'nginx as the origin lowers its own add_header',
      tags => ['20:positive'], port => 8082, uri => '/own/',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '0' } },
    { description => 'nginx as the origin, both ways',
      tags => ['20:positive'], port => 8082, uri => '/own-both/',
      expected => { within => [54000, 66000], spread => [58000, 62000],
                    base => '0' } },
    { description => 'off sends the field as received',
      tags => ['20:negative'], uri => '/off/a.txt',
      expected => { line => $long } },
    { description => 'without the directive the field is as received',
      tags => ['20:negative'], uri => '/none/a.txt',
      expected => { line => $long } },
    { description => 'a response without a companion is sent as received',
      tags => ['20:negative'], uri => '/seconds/a.txt',
      expected => { line => 'public, max-age=60' } },
    { description => 'a malformed companion is sent as received',
      tags => ['20:negative'], uri => '/malformed/a.txt',
      expected => { line => 'max-age=60, max-age-ms=0.5' } },
    { description => 'at 50% values reach down past what 10% allows',
      tags => ['20:boundary'], uri => '/half/a.txt',
      expected => { within => [30000, 60000], spread => [45000, 50000] } },
    { description => 'at 1% values stay within one part in a hundred',
      tags => ['20:boundary'], uri => '/one/a.txt',
      expected => { within => [59400, 60000], spread => [59700, 59800] } },
    { description => 'a location inherits the percentage',
      tags => ['20:corner'], uri => '/outer/inner/a.txt',
      expected => { within => [48000, 60000], spread => [52000, 56000] } },
    { description => 'off in a location overrides the level above',
      tags => ['20:corner'], uri => '/outer/off/a.txt',
      expected => { line => $long } },
    { description => 'a companion on a second line from upstream is lowered',
      tags => ['20:corner'], uri => '/lines/a.txt',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '0' } },
    { description => 'expires keeps its line and add_header is lowered',
      tags => ['20:corner'], port => 8082, uri => '/expires/',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '60' } },
    { description => 'a location with no add_header or expires in effect',
      tags => ['20:corner'], uri => '/bare/a.txt',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '0' } },
    { description => 'a response not from the cache is lowered as well',
      tags => ['20:corner'], uri => '/nocache/a.txt',
      expected => { within => [54000, 60000], spread => [56000, 58000],
                    base => '0' } },
);

# The cache decides with the lifetime it received, 400 ms, whatever it
# sends: at 50% it sends 200 to 400.
my @expiry = (
    { description => 'fresh past the lowest lifetime sent',
      tags => ['20:positive'], wait => 0.3, expected => 'HIT' },
    { description => 'stale after the lifetime received',
      tags => ['20:boundary'], wait => 0.3, expected => 'EXPIRED' },
);

# A response sent with an age can lose only a share of what is left of its
# lifetime, 2000 ms here, so that it never arrives already stale.  Each row
# waits, then makes its requests, and each response is checked against the
# age it carries itself: Age-Ms, or Age where that is all there is.  In
# expected:
#
#   percent  the lowest value allowed is 2000 less this share of
#            (2000 - age), and the response is never at or below its age
#   highest  no value is above this
#   raised   some value is above 2000
#   differ   the values are not all the same
#   cache    X-Cache of every response
#   fine     0: no response carries Age-Ms
#   exact    max-age-ms of every response
#   status   the status of every response (200 unless given)

my @aged = (
    { description => 'hits part of the way through lose a share of the rest',
      tags => ['20:positive'], uri => '/aged/a.txt', wait => 0.7,
      expected => { percent => 50, highest => 2000, differ => 1,
                    cache => 'HIT' } },
    { description => 'both ways: lowered by the rest, raised by the whole',
      tags => ['20:positive'], uri => '/aged-both/a.txt', wait => 0.7,
      expected => { percent => 50, highest => 3000, raised => 1,
                    cache => 'HIT' } },
    { description => 'a response served stale keeps the lifetime it had',
      tags => ['20:negative'], uri => '/stale/a.txt', wait => 0.5,
      again => 4, expected => { exact => 300, cache => 'STALE' } },
    { description => 'hits at the end of the lifetime are not stale on arrival',
      tags => ['20:boundary'], uri => '/aged/a.txt?late', wait => 1.9,
      expected => { percent => 50, highest => 2000 } },
    { description => 'where Age-Ms is withheld the share follows Age',
      tags => ['20:corner'], uri => '/aged-seconds/a.txt', wait => 1.2,
      expected => { percent => 50, highest => 2000, differ => 1, fine => 0,
                    cache => 'HIT' } },
    { description => 'an Age forwarded from upstream without a cache counts',
      tags => ['20:corner'], uri => '/aged-forwarded/a.txt', wait => 0,
      expected => { percent => 50, highest => 2000, differ => 1 } },
    { description => 'a 304 from an aged entry is lowered like a 200',
      tags => ['20:corner'], uri => '/aged-validated/a.txt', wait => 0.7,
      conditional => 1,
      expected => { status => 304, percent => 50, highest => 2000,
                    differ => 1 } },
);

my $t = Test::Nginx->new()->has(qw/http proxy cache/);

$t->write_file_expand('nginx.conf', <<'CONF');
%%TEST_GLOBALS%%
daemon off;
events {}
http {
    %%TEST_GLOBALS_HTTP%%
    proxy_cache_path %%TESTDIR%%/cache keys_zone=fine:1m;
    server {
        listen 127.0.0.1:8080;
        proxy_cache fine;
        proxy_cache_fine_time origin;
        proxy_cache_fine_age_header on;
        add_header X-Cache $upstream_cache_status;

        location /down/ {
            proxy_pass http://127.0.0.1:8081/long/;
            cache_fine_jitter 10%;
        }
        location /validated/ {
            proxy_pass http://127.0.0.1:8081/validated/;
            cache_fine_jitter 10%;
        }
        location /both/ {
            proxy_pass http://127.0.0.1:8081/long/;
            cache_fine_jitter 10% both;
        }
        location /half/ {
            proxy_pass http://127.0.0.1:8081/long/;
            cache_fine_jitter 50% down;
        }
        location /one/ {
            proxy_pass http://127.0.0.1:8081/long/;
            cache_fine_jitter 1%;
        }
        location /off/ {
            proxy_pass http://127.0.0.1:8081/long/;
            cache_fine_jitter off;
        }
        location /none/ {
            proxy_pass http://127.0.0.1:8081/long/;
        }
        location /window/ {
            proxy_pass http://127.0.0.1:8081/window/;
            cache_fine_jitter 10%;
        }
        location /seconds/ {
            proxy_pass http://127.0.0.1:8081/seconds/;
            cache_fine_jitter 50% both;
        }
        location /malformed/ {
            proxy_pass http://127.0.0.1:8081/malformed/;
            cache_fine_jitter 50% both;
        }
        location /lines/ {
            proxy_pass http://127.0.0.1:8081/lines/;
            cache_fine_jitter 10%;
        }
        location /short/ {
            proxy_pass http://127.0.0.1:8081/short/;
            cache_fine_jitter 50%;
        }
        location /bare/ {
            proxy_pass http://127.0.0.1:8081/long/;
            add_header_inherit off;
            cache_fine_jitter 10%;
        }
        location /nocache/ {
            proxy_pass http://127.0.0.1:8081/long/;
            proxy_cache off;
            cache_fine_jitter 10%;
        }
        location /aged/ {
            proxy_pass http://127.0.0.1:8081/two/;
            cache_fine_jitter 50%;
        }
        location /aged-both/ {
            proxy_pass http://127.0.0.1:8081/two/;
            cache_fine_jitter 50% both;
        }
        location /aged-seconds/ {
            proxy_pass http://127.0.0.1:8081/two/;
            proxy_cache_fine_age_header off;
            cache_fine_jitter 50%;
        }
        location /aged-forwarded/ {
            proxy_pass http://127.0.0.1:8081/aged/;
            proxy_cache off;
            cache_fine_jitter 50%;
        }
        location /aged-validated/ {
            proxy_pass http://127.0.0.1:8081/two-validated/;
            cache_fine_jitter 50%;
        }
        location /stale/ {
            proxy_pass http://127.0.0.1:8081/stale/;
            proxy_cache_background_update on;
            proxy_cache_use_stale updating;
            cache_fine_jitter 50%;
        }
        location /outer/ {
            cache_fine_jitter 20%;
            location /outer/inner/ {
                proxy_pass http://127.0.0.1:8081/long/;
            }
            location /outer/off/ {
                proxy_pass http://127.0.0.1:8081/long/;
                cache_fine_jitter off;
            }
        }
    }
    server {
        listen 127.0.0.1:8081;
        location /long/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=60000';
        }
        # With max-age=0 a cached response is not answered with a 304.
        location /validated/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=60, max-age-ms=60000';
        }
        location /window/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=60000, stale-while-revalidate=0, stale-while-revalidate-ms=120000';
        }
        location /seconds/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'public, max-age=60';
        }
        location /malformed/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=60, max-age-ms=0.5';
        }
        location /lines/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0';
            add_header Cache-Control 'max-age-ms=60000';
        }
        location /short/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=400';
        }
        location /two/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=2000';
        }
        location /two-validated/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=2, max-age-ms=2000';
        }
        location /aged/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=2000';
            add_header Age 1;
        }
        location /stale/ {
            alias %%TESTDIR%%/;
            add_header Cache-Control 'max-age=0, max-age-ms=300, stale-while-revalidate=30, stale-while-revalidate-ms=30000';
        }
    }
    server {
        listen 127.0.0.1:8082;
        location /own/ {
            add_header Cache-Control 'max-age=0, max-age-ms=60000';
            cache_fine_jitter 10%;
            return 200 'manifest';
        }
        location /own-both/ {
            add_header Cache-Control 'max-age=0, max-age-ms=60000';
            cache_fine_jitter 10% both;
            return 200 'manifest';
        }
        location /expires/ {
            expires 60;
            add_header Cache-Control 'max-age-ms=60000';
            cache_fine_jitter 10%;
            return 200 'manifest';
        }
    }
}
CONF

$t->write_file('a.txt', 'manifest');

sub fetch {
    my ($row, $etag) = @_;
    my $fields = $etag ? "If-None-Match: $etag\r\n" : '';
    return http("GET $row->{uri} HTTP/1.0\r\nHost: localhost\r\n$fields\r\n",
        PeerAddr => '127.0.0.1:' . port($row->{port} // 8080));
}

# Arguments of the Cache-Control directives of a response, by name, and
# the field as one line.
sub policy {
    my ($response) = @_;
    my @lines = $response =~ /^Cache-Control: (.*?)\r?$/mig;
    my %arguments = map { /^\s*([^=\s]+)(?:=(.*?))?\s*$/ ? (lc $1, $2 // '') : () }
        map { split /,/ } @lines;
    return (join(', ', @lines), \%arguments);
}

# What is wrong with the responses to one row; empty when nothing is.
sub problems {
    my ($row, @responses) = @_;
    my $expected = $row->{expected};
    my $status = $expected->{status} // 200;
    my (@problems, @lifetimes);

    for my $response (@responses) {
        my ($line, $arguments) = policy($response);

        push @problems, "status in: $1"
            if $response =~ m{^(HTTP/1\.\d (\d+))} && $2 != $status;
        push @problems, "field is '$line'"
            if defined $expected->{line} && $line ne $expected->{line};
        push @problems, "max-age is '$arguments->{'max-age'}'"
            if defined $expected->{base}
               && ($arguments->{'max-age'} // 'none') ne $expected->{base};

        my $lifetime = $arguments->{'max-age-ms'} // '';
        next unless $expected->{within};
        if ($lifetime !~ /^\d+$/) {
            push @problems, "field is '$line'";
            next;
        }
        push @lifetimes, $lifetime;

        if ($expected->{window}) {
            my $window = $arguments->{'stale-while-revalidate-ms'} // -1;
            push @problems, "window $window beside lifetime $lifetime"
                if abs($window - $expected->{window} * $lifetime) > 2;
        }

        if ($expected->{ages}) {
            push @problems, 'Age is not 0' if $response !~ /^Age: 0\r?$/mi;
            push @problems, 'no small Age-Ms'
                if $response !~ /^Age-Ms: \d{1,4}\r?$/mi;
        }
    }

    if ($expected->{within}) {
        my ($low, $high) = (sort { $a <=> $b } @lifetimes)[0, -1];
        push @problems, 'no lifetimes' unless @lifetimes;
        push @problems, "lifetimes from $low to $high"
            if @lifetimes && ($low < $expected->{within}[0]
                              || $high > $expected->{within}[1]);
        push @problems, "lifetimes from $low to $high are not spread"
            if @lifetimes && $expected->{spread}
               && !($low < $expected->{spread}[0]
                    && $high > $expected->{spread}[1]);
    }

    return join '; ', @problems;
}

# What is wrong with the responses to one row of @aged.
sub aged_problems {
    my ($row, @responses) = @_;
    my $expected = $row->{expected};
    my $status = $expected->{status} // 200;
    my (@problems, %seen, $above);

    for my $response (@responses) {
        my ($line, $arguments) = policy($response);
        my $lifetime = $arguments->{'max-age-ms'} // '';
        my ($fine) = $response =~ /^Age-Ms: (\d+)\r?$/mi;
        my ($seconds) = $response =~ /^Age: (\d+)\r?$/mi;
        my $age = $fine // ($seconds // 0) * 1000;

        push @problems, "status in: $1"
            if $response =~ m{^(HTTP/1\.\d (\d+))} && $2 != $status;
        push @problems, "X-Cache is not $expected->{cache}"
            if $expected->{cache}
               && $response !~ /^X-Cache: $expected->{cache}\r?$/mi;
        push @problems, 'Age-Ms is sent'
            if defined $expected->{fine} && !$expected->{fine}
               && defined $fine;

        if ($lifetime !~ /^\d+$/) {
            push @problems, "field is '$line'";
            next;
        }

        $seen{$lifetime} = 1;
        $above = 1 if $lifetime > 2000;

        push @problems, "lifetime $lifetime, not $expected->{exact}"
            if defined $expected->{exact} && $lifetime != $expected->{exact};
        push @problems, "lifetime $lifetime above $expected->{highest}"
            if $expected->{highest} && $lifetime > $expected->{highest};

        next unless $expected->{percent};

        push @problems, "lifetime $lifetime at age $age is stale on arrival"
            if $age < 2000 && $lifetime <= $age;
        push @problems, "lifetime $lifetime at age $age is too low"
            if $age < 2000
               && $lifetime < 2000 - (2000 - $age) * $expected->{percent} / 100;
        push @problems, "lifetime $lifetime at age $age was changed"
            if $age >= 2000 && $lifetime != 2000;
    }

    push @problems, 'the lifetimes are all the same'
        if $expected->{differ} && keys %seen < 2;
    push @problems, 'no lifetime was raised'
        if $expected->{raised} && !$above;

    return join '; ', @problems;
}

$t->try_run('no cache_fine_jitter')->plan(@rows + @aged + @expiry + 3);

###############################################################################

for my $row (@rows) {
    my $first = fetch($row);
    my ($etag) = $first =~ /^ETag: (.*?)\r?$/mi;
    my @responses = map { fetch($row, $row->{conditional} ? $etag : undef) }
        1 .. $requests;
    is(problems($row, @responses), '', $row->{description});
}

for my $row (@aged) {
    my $first = fetch($row);
    my ($etag) = $first =~ /^ETag: (.*?)\r?$/mi;
    my @responses;

    # A stale response is served once for each expiry, so those rows take
    # one response a cycle; the others take theirs together.
    for (0 .. $row->{again} // 0) {
        sleep $row->{wait};
        push @responses, map { fetch($row, $row->{conditional} ? $etag : undef) }
            1 .. ($row->{again} ? 1 : $requests);
        sleep 0.2 if $row->{again};
    }

    is(aged_problems($row, @responses), '', $row->{description});
}

my $short = { uri => '/short/a.txt' };
fetch($short);
for my $row (@expiry) {
    sleep $row->{wait};
    like(fetch($short), qr/^X-Cache: $row->{expected}\r?$/mi,
        $row->{description});
}

# 20:corner what is stored is what was received, after every hit above.
my $cache = $t->testdir() . '/cache';
my @stored = map { $t->read_file("cache/$_") }
    grep { -f "$cache/$_" } map { s{^\Q$cache\E/}{}r } glob("$cache/*");
my @held = grep { /max-age-ms=/ } @stored;
cmp_ok(scalar @held, '>=', 5, 'stored responses with a companion');
is(scalar(grep { !/max-age-ms=(?:60000|2000|400|300|0\.5)\b/ } @held), 0,
    'no stored lifetime was changed');

# 20:negative the base directive and the ages are never the ones moved.
unlike(join('', map { fetch({ uri => '/half/a.txt' }) } 1 .. $requests),
    qr/^Cache-Control: .*max-age=(?!0\b)/mi, 'max-age is never changed');

###############################################################################
