#!/usr/bin/perl

# (C) Dave Seddon

# Tests for http proxy cache, millisecond freshness: a stored entry after a
# 304.  Where the 304 leaves the stored header block the same length, the
# entry is updated in place and the next request is served from it.
# Otherwise the entry is retired and the next request fetches it in full.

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

# Each row stores a response with a 200 ms lifetime, waits until it is
# stale, and sends a request that the origin answers with a 304.  "fields"
# are the fields of that 304, where "same" stands for the stored value.
# The stored response has Cache-Control "max-age=0, max-age-ms=200", ETag
# "v1" and a Date ending in 10:00:00.
#
# expected: cache is the status of the next request, origin the number of
# origin requests it causes, date the seconds of the Date it carries ("now"
# for this server's own time), and later the status of a request 400 ms
# after that.

my $policy = 'max-age=0, max-age-ms=200';

my @cases = (
    { description => '304 repeats the stored fields',
      tags => ['11:positive'],
      uri => '/fine/same',
      fields => { cc => $policy, etag => '"v1"', date => '07' },
      expected => { cache => 'HIT', origin => 0, date => '07',
                    later => 'REVALIDATED' } },
    { description => '304 with only a Date',
      tags => ['11:positive'],
      uri => '/fine/dateonly',
      fields => { date => '07' },
      expected => { cache => 'HIT', origin => 0, date => '07',
                    later => 'REVALIDATED' } },
    { description => '304 with a longer Cache-Control retires the entry',
      tags => ['11:negative'],
      uri => '/fine/longer',
      fields => { cc => 'max-age=0, max-age-ms=20000', etag => '"v1"',
                  date => '07' },
      expected => { cache => 'MISS', origin => 1, date => '00',
                    later => 'REVALIDATED' } },
    { description => '304 with a new ETag retires the entry',
      tags => ['11:negative'],
      uri => '/fine/etag',
      fields => { cc => $policy, etag => '"v2-longer"', date => '07' },
      expected => { cache => 'MISS', origin => 1, date => '00',
                    later => 'REVALIDATED' } },
    { description => 'Cache-Control of the same length is applied in place',
      tags => ['11:boundary'],
      uri => '/fine/samelen',
      fields => { cc => 'max-age=0, max-age-ms=900', etag => '"v1"',
                  date => '07' },
      expected => { cache => 'HIT', origin => 0, date => '07',
                    later => 'HIT' } },
    { description => 'Cache-Control one byte shorter retires the entry',
      tags => ['11:boundary'],
      uri => '/fine/shorter',
      fields => { cc => 'max-age=0, max-age-ms=90', etag => '"v1"',
                  date => '07' },
      expected => { cache => 'MISS', origin => 1, date => '00',
                    later => 'REVALIDATED' } },
    { description => 'new ETag of the same length retires the entry',
      tags => ['11:corner'],
      uri => '/fine/etaglen',
      fields => { cc => $policy, etag => '"v2"', date => '07' },
      expected => { cache => 'MISS', origin => 1, date => '00',
                    later => 'REVALIDATED' } },
    { description => '304 without Date or Cache-Control',
      tags => ['11:corner'],
      uri => '/fine/bare',
      fields => { etag => '"v1"' },
      expected => { cache => 'HIT', origin => 0, date => 'now',
                    later => 'REVALIDATED' } },
    { description => '304 that drops fine time retires the entry',
      tags => ['11:corner'],
      uri => '/fine/coarse',
      fields => { cc => 'max-age=0, max-age-xx=200', etag => '"v1"',
                  date => '07' },
      expected => { cache => 'MISS', origin => 1, date => '00',
                    later => 'REVALIDATED' } },
    { description => 'location without fine time, stock behaviour',
      tags => ['11:corner'],
      uri => '/stock/same',
      fields => { cc => 'max-age=1', etag => '"v1"', date => '07' },
      expected => { cache => 'HIT', origin => 0, date => '00',
                    later => 'HIT' } },
);

# Each row stores a response with a 60 s lifetime.  The server is then
# stopped, "change" milliseconds are added to the clock offset kept in the
# cache file, as a step of the clock would, and the server is started.
#
# expected: first is the status of the first request after that, next the
# status of the one after, and origin the number of origin requests that
# one causes.

my $long = 'max-age=0, max-age-ms=60000';

my @clock = (
    { description => 'offset unchanged, entry is reused without a request',
      tags => ['16:positive'],
      uri => '/fine/clock/kept', change => 0,
      fields => { cc => $long, etag => '"v1"', date => '07' },
      expected => { first => 'HIT', next => 'HIT', origin => 0 } },
    { description => 'refused entry is validated and kept by a 304',
      tags => ['16:corner'],
      uri => '/fine/clock/step', change => 50,
      fields => { cc => $long, etag => '"v1"', date => '07' },
      expected => { first => 'REVALIDATED', next => 'HIT', origin => 0 } },
    { description => 'refused entry, 304 of another length, is retired',
      tags => ['16:negative'],
      uri => '/fine/clock/longer', change => 50,
      fields => { cc => 'max-age=0, max-age-ms=600000', etag => '"v1"',
                  date => '07' },
      expected => { first => 'REVALIDATED', next => 'MISS', origin => 1 } },
    { description => 'refused entry, 304 without fields, is kept',
      tags => ['16:boundary'],
      uri => '/fine/clock/bare', change => -50,
      fields => { etag => '"v1"' },
      expected => { first => 'REVALIDATED', next => 'HIT', origin => 0 } },
);

# Each row stores a response that arrived with "Age: 0" and "Age-Ms: 200"
# and a 1000 ms lifetime, waits 900 ms so that it is stale at an age of
# about 1100 ms, and sends a request that the origin answers with a 304.
# "fields" are the fields of that 304; "stored" replaces the Cache-Control
# of the stored response, and "wait" the 900 ms.  A cache that answers 304 from its own stored
# response is expected to say how old that response is.  Where it does not,
# the entry must not be taken as new: it keeps the age it had.
#
# expected: age is the range of the Age-Ms sent with the validated response,
# fine the value of $upstream_cache_fine_status for it, next the cache
# status of the request after, and nextage the range of its Age-Ms.

my $second = 'max-age=0, max-age-ms=1000';

my @aged = (
    { description => '304 from a cache with a consistent pair',
      tags => ['21:positive'],
      uri => '/trusted/pair',
      fields => { cc => $second, etag => '"v1"', age => 0, age_ms => 100 },
      expected => { age => [100, 600], fine => 'used', next => 'HIT',
                    nextage => [100, 700] } },
    { description => '304 from a cache without an age keeps the stored age',
      tags => ['21:negative'],
      uri => '/trusted/none',
      fields => { cc => $second, etag => '"v1"' },
      expected => { age => [1100, 1900], fine => 'kept',
                    next => 'REVALIDATED', nextage => [1100, 1999] } },
    { description => '304 from a cache with Age alone keeps the stored age',
      tags => ['21:negative'],
      uri => '/trusted/ageonly',
      fields => { cc => $second, etag => '"v1"', age => 0 },
      expected => { age => [1100, 1900], fine => 'kept',
                    next => 'REVALIDATED', nextage => [1100, 1999] } },
    { description => '304 whose Age and Age-Ms disagree keeps the stored age',
      tags => ['21:boundary'],
      uri => '/trusted/disagree',
      fields => { cc => $second, etag => '"v1"', age => 5, age_ms => 100 },
      expected => { age => [1100, 1900], fine => 'kept',
                    next => 'REVALIDATED', nextage => [1100, 1999] } },
    { description => 'kept age governs where the base would allow reuse',
      tags => ['21:corner'],
      uri => '/trusted/base',
      stored => 'max-age=60, max-age-ms=1000',
      fields => { cc => 'max-age=60, max-age-ms=1000', etag => '"v1"' },
      expected => { age => [1100, 1900], fine => 'kept',
                    next => 'REVALIDATED', nextage => [1100, 1999] } },
    { description => '304 from an origin without an age starts at zero',
      tags => ['21:corner'],
      uri => '/origin/none', wait => 1.1,
      fields => { cc => $second, etag => '"v1"' },
      expected => { age => [0, 500], fine => 'used', next => 'HIT',
                    nextage => [0, 600] } },
);

# Each row stores a response, waits "wait" seconds, and sends a request
# with "If-None-Match", which this server answers from the stored response.
#
# expected: status of that answer, its Age, and the range of its Age-Ms
# ("none" where the field must be absent).

my @sent = (
    { description => '304 from a stored response a second old carries its age',
      tags => ['21:positive'],
      uri => '/sender/aged', wait => 1.1,
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 304, age => 1, age_ms => [1100, 1900] } },
    { description => '304 where Age-Ms is withheld still carries Age',
      tags => ['21:negative'],
      uri => '/sender-quiet/aged', wait => 1.1,
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 304, age => 1, age_ms => 'none' } },
    { description => '304 from a stored response just received',
      tags => ['21:boundary'],
      uri => '/sender/new', wait => 0,
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 304, age => 0, age_ms => [0, 500] } },
    { description => 'a base of max-age=0 does not prevent the 304',
      tags => ['22:corner'],
      uri => '/sender/zero', wait => 0.2,
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 304, age => 0, age_ms => [200, 900] } },
    { description => 'a base above zero answers 304 as it did',
      tags => ['22:positive'],
      uri => '/sender/base', wait => 0.2,
      stored => 'max-age=60, max-age-ms=5000',
      expected => { status => 304, age => 0, age_ms => [200, 900] } },
    { description => 'the last validator of a list is the one that matches',
      tags => ['22:boundary'],
      uri => '/sender/list', wait => 0.2, validator => '"v9", "v1"',
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 304, age => 0, age_ms => [200, 900] } },
    { description => 'a validator that does not match gets the response',
      tags => ['22:negative'],
      uri => '/sender/other', wait => 0.2, validator => '"v9"',
      stored => 'max-age=0, max-age-ms=5000',
      expected => { status => 200, age => 0, age_ms => [200, 900] } },
);

my $t = Test::Nginx->new()->has(qw/http proxy cache/);

$t->write_file_expand('nginx.conf', <<'CONF');
%%TEST_GLOBALS%%
daemon off;
events {}
http {
    %%TEST_GLOBALS_HTTP%%
    proxy_cache_path %%TESTDIR%%/cache keys_zone=fine:1m;
    proxy_cache_path %%TESTDIR%%/stock keys_zone=stock:1m;
    proxy_cache_revalidate on;
    proxy_pass_header Date;
    add_header X-Cache $upstream_cache_status always;
    add_header X-Fine $upstream_cache_fine_status always;

    server {
        listen 127.0.0.1:8080;

        location /fine/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache fine;
            proxy_cache_fine_time origin;
        }

        location /stock/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache stock;
        }

        location /trusted/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache fine;
            proxy_cache_fine_time trusted;
            proxy_cache_fine_age_header on;
        }

        location /origin/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache fine;
            proxy_cache_fine_time origin;
            proxy_cache_fine_age_header on;
        }

        location /sender/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache fine;
            proxy_cache_fine_time origin;
            proxy_cache_fine_age_header on;
        }

        location /sender-quiet/ {
            proxy_pass http://127.0.0.1:8081;
            proxy_cache fine;
            proxy_cache_fine_time origin;
        }
    }
}
CONF

my $log = $t->testdir() . '/origin.log';
my %fields = map { $_->{uri} => $_->{fields} } @cases, @clock, @aged;
my %stored = map { $_->{uri} => $_->{stored} // $second } @aged, @sent;

$t->run_daemon(\&origin, $log, \%fields, $policy, $long, \%stored);
$t->try_run('no proxy_cache_fine_time')
    ->plan(6 * @cases + 4 * @clock + 5 * @aged + 3 * @sent);
$t->waitforsocket('127.0.0.1:' . port(8081));

###############################################################################

sub cache { $_[0] =~ /^X-Cache: (\w+)/mi ? $1 : 'none' }
sub seconds {
    return 'none' unless $_[0] =~ /^Date: (.*)\r?$/mi;
    return $1 =~ /^Thu, 26 Nov 2026 10:00:(\d\d) GMT/ ? $1 : 'now';
}

sub origins {
    my ($uri) = @_;
    open my $in, '<', $log or return 0;
    return scalar grep { /^\Q$uri\E$/ } <$in>;
}

for my $case (@cases) {
    my ($uri, $expected) = @$case{qw/uri expected/};
    my $stale = $uri =~ m{^/stock/} ? 2.1 : 0.25;

    is(cache(http_get($uri)), 'MISS', "$case->{description}: fill");
    sleep $stale;
    is(cache(http_get($uri)), 'REVALIDATED',
        "$case->{description}: validated with a 304");

    my $before = origins($uri);
    my $next = http_get($uri);

    is(cache($next), $expected->{cache}, "$case->{description}: next request");
    is(origins($uri) - $before, $expected->{origin},
        "$case->{description}: origin requests");
    is(seconds($next), $expected->{date}, "$case->{description}: Date");

    sleep 0.4;
    is(cache(http_get($uri)), $expected->{later},
        "$case->{description}: 400 ms later");
}

# A 304 from a cache gives the entry the age it carries, or leaves it the
# age it had.

sub field { $_[0] =~ /^\Q$_[1]\E: (\S+)/mi ? $1 : 'none' }

sub within {
    my ($got, $range) = @_;
    return $got eq 'none' unless ref $range;
    return $got =~ /^\d+$/ && $got >= $range->[0] && $got <= $range->[1];
}

for my $case (@aged) {
    my ($uri, $expected) = @$case{qw/uri expected/};

    http_get($uri);
    sleep($case->{wait} // 0.9);

    my $validated = http_get($uri);

    is(cache($validated), 'REVALIDATED',
        "$case->{description}: validated with a 304");
    ok(within(field($validated, 'Age-Ms'), $expected->{age}),
        "$case->{description}: Age-Ms " . field($validated, 'Age-Ms'));
    is(field($validated, 'X-Fine'), $expected->{fine},
        "$case->{description}: fine status");

    my $next = http_get($uri);

    is(cache($next), $expected->{next}, "$case->{description}: next request");
    ok(within(field($next, 'Age-Ms'), $expected->{nextage}),
        "$case->{description}: next Age-Ms " . field($next, 'Age-Ms'));
}

# A 304 that this server answers from a stored response carries its age.

for my $case (@sent) {
    my ($uri, $expected) = @$case{qw/uri expected/};
    my $validator = $case->{validator} // '"v1"';

    http_get($uri);
    sleep $case->{wait};

    my $answer = http(<<EOF);
GET $uri HTTP/1.0
Host: localhost
If-None-Match: $validator

EOF

    like($answer, qr/^HTTP\/1\.1 $expected->{status} /,
        "$case->{description}: status");
    is(field($answer, 'Age'), $expected->{age}, "$case->{description}: Age");
    ok(within(field($answer, 'Age-Ms'), $expected->{age_ms}),
        "$case->{description}: Age-Ms " . field($answer, 'Age-Ms'));
}

# A fine entry is refused when the clock offset has changed.  It is then
# validated like an expired one, and a 304 keeps it.

my $cache_dir = $t->testdir() . '/cache';

sub offset_change {
    my ($uri, $change) = @_;

    for my $file (glob("$cache_dir/*")) {
        open my $fh, '+<:raw', $file or die "Open $file: $!";
        read($fh, my $head, 1024);
        next unless $head =~ /\nKEY: \S+\Q$uri\E\n/;

        # The offset is the last four bytes of the 336-byte fixed header.
        my $offset = (unpack('L', substr($head, 332, 4)) + $change) % 2 ** 32;

        seek($fh, 332, 0);
        print $fh pack('L', $offset);
        close $fh;
        return;
    }

    die "No cache file for $uri";
}

is(cache(http_get($_->{uri})), 'MISS', "$_->{description}: fill") for @clock;

$t->stop();
offset_change($_->{uri}, $_->{change}) for @clock;
$t->run();

for my $case (@clock) {
    my ($uri, $expected) = @$case{qw/uri expected/};

    is(cache(http_get($uri)), $expected->{first},
        "$case->{description}: first request");

    my $before = origins($uri);

    is(cache(http_get($uri)), $expected->{next},
        "$case->{description}: next request");
    is(origins($uri) - $before, $expected->{origin},
        "$case->{description}: origin requests");
}

###############################################################################

sub origin {
    my ($log, $fields, $policy, $long, $stored) = @_;

    my $server = IO::Socket::INET->new(
        Proto => 'tcp',
        LocalAddr => '127.0.0.1:' . port(8081),
        Listen => 16,
        Reuse => 1
    )
        or die "Can't create listening socket: $!\n";

    while (my $client = $server->accept()) {
        $client->autoflush(1);

        my ($uri, $conditional) = ('', 0);
        while (<$client>) {
            $uri = $1 if /^GET (\S+) HTTP/;
            $conditional = 1 if /^If-None-Match:/i;
            last if /^\x0d?\x0a?$/;
        }
        next unless $uri;

        open my $out, '>>', $log or die "Can't write $log: $!\n";
        print $out "$uri\n";
        close $out;

        my $date = 'Thu, 26 Nov 2026 10:00:';
        my $stock = $uri =~ m{^/stock/};

        if ($conditional) {
            my $f = $fields->{$uri} // {};
            my $head = "HTTP/1.1 304 Not Modified\x0d\x0a";
            $head .= "Date: $date$f->{date} GMT\x0d\x0a" if $f->{date};
            $head .= "Cache-Control: $f->{cc}\x0d\x0a" if $f->{cc};
            $head .= "ETag: $f->{etag}\x0d\x0a" if $f->{etag};
            $head .= "Age: $f->{age}\x0d\x0a" if defined $f->{age};
            $head .= "Age-Ms: $f->{age_ms}\x0d\x0a" if defined $f->{age_ms};
            print $client $head . "Connection: close\x0d\x0a\x0d\x0a";

        } else {
            my $body = 'manifest';
            print $client "HTTP/1.1 200 OK\x0d\x0a"
                . "Date: ${date}00 GMT\x0d\x0a"
                . 'Cache-Control: ' . ($stock ? 'max-age=1'
                    : $uri =~ m{/clock/} ? $long
                    : $stored->{$uri} // $policy)
                . "\x0d\x0a"
                . ($uri =~ m{^/trusted/} ? "Age: 0\x0d\x0aAge-Ms: 200\x0d\x0a"
                    : '')
                . "ETag: \"v1\"\x0d\x0a"
                . "Content-Length: " . length($body) . "\x0d\x0a"
                . "Connection: close\x0d\x0a\x0d\x0a$body";
        }
        close $client;
    }
}

###############################################################################
