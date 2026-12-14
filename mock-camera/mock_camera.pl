#!/usr/bin/env perl
# Mock Ricoh GR IV / GR III Wi-Fi camera for tests and Simulator runs.
#
# Speaks the community-documented HTTP API (http://192.168.0.1/v1/...) on localhost:
#   GET  /v1/ping, /v1/props, /v1/photos[?storage=in|sd], /v1/photos/<dir>/<file>[?size=thumb|view]
#   GET  /v1/photos/<dir>/<file>/info
#   PUT  /v1/params/camera            (form: effect=...)
#   DELETE /v1/photos/<dir>/<file>    (only when config delete=1; real cameras: unknown, see docs)
#   POST /v1/device/wlan/finish
# Test controls (not on a real camera):
#   POST /_mock/config   JSON merged into the config (see %DEFAULT_CONFIG)
#   POST /_mock/sleep?seconds=N   camera "turns off": connections are dropped for N seconds
#   GET  /_mock/stats    counters (requests, max concurrent downloads, deleted files, ...)
#
# Usage: perl mock_camera.pl [--port 0] [--model gr4|gr3] [--state DIR] [--photos N]
# Prints "PORT <n>" on stdout once listening. Only core Perl modules are used,
# so it runs on stock macOS and Linux.
use strict;
use warnings;
use IO::Socket::INET;
use JSON::PP;
use Fcntl qw(:flock SEEK_SET);
use File::Temp qw(tempdir);
use POSIX qw(strftime :sys_wait_h);
use Time::HiRes qw(time sleep);

my %opt = (port => 0, model => 'gr4', state => '', photos => 6, host => '127.0.0.1');
while (my $a = shift @ARGV) {
    if ($a =~ /^--(port|model|state|photos|host)$/) { $opt{$1} = shift @ARGV }
    elsif ($a eq '--help') { print "see header\n"; exit 0 }
}
my $STATE = $opt{state} || tempdir('grmock-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $json = JSON::PP->new->canonical->utf8;

my %DEFAULT_CONFIG = (
    model           => ($opt{model} eq 'gr3' ? 'RICOH GR III' : 'RICOH GR IV'),
    range           => 0,       # real GR cameras ignore Range; 1 = honour it
    delete          => 0,       # 1 = accept DELETE
    storage_param   => 'storage',  # the only query name accepted for storage
    max_conn        => 3,       # downloads beyond this get 503
    drop_after      => 0,       # bytes; >0 = cut the connection after this many body bytes
    drop_count      => 0,       # how many downloads to cut
    rate            => 0,       # bytes/sec per download (0 = unlimited)
    jpeg_size       => 200_000,
    raw_size        => 600_000,
);

# ---- shared state (files + flock, because each connection is a forked child) ----
sub state_path { "$STATE/$_[0]" }
sub with_state {
    my ($fn) = @_;
    open(my $lk, '>>', state_path('lock')) or die $!;
    flock($lk, LOCK_EX);
    my $s = {};
    if (open(my $fh, '<', state_path('state.json'))) { local $/; my $t = <$fh>; $s = $json->decode($t) if $t; close $fh }
    $s->{config} //= {%DEFAULT_CONFIG};
    $s->{stats} //= {requests => 0, downloads => 0, active => 0, max_active => 0, deleted => [], drops => 0, rejected => 0};
    $s->{deleted} //= {};
    $s->{effect} //= 'col_standard';
    my $r = $fn->($s);
    open(my $out, '>', state_path('state.json.tmp')) or die $!;
    print $out $json->encode($s); close $out;
    rename(state_path('state.json.tmp'), state_path('state.json'));
    close $lk;
    return $r;
}
with_state(sub { 1 });

# ---- the fake card ----
# Shot i: R00001<i>.JPG always; DNG for every shot; one MOV. Exposure comp varies so
# the exposure rules have something to chew on.
sub card {
    my ($cfg) = @_;
    my @shots;
    my $n = $opt{photos};
    for my $i (1 .. $n) {
        my $stem = sprintf('R%07d', 100 + $i);
        my $storage = ($cfg->{model} =~ /GR IV/) ? ($i % 2 ? 'sd1' : 'in') : undef;
        my $dir = ($cfg->{model} =~ /GR IV/ && $storage eq 'in') ? '100RICOH' : '101RICOH';
        my $xv = (0, '+2.0', '-2.0', '+0.3', '-0.7', 0)[$i % 6];
        push @shots, {storage => $storage, dir => $dir, name => "$stem.JPG", xv => $xv};
        push @shots, {storage => $storage, dir => $dir, name => "$stem.DNG", xv => $xv};
    }
    push @shots, {storage => ($cfg->{model} =~ /GR IV/ ? 'sd1' : undef), dir => '101RICOH', name => 'R0000999.MOV', xv => 0};
    return @shots;
}

sub file_bytes {
    my ($cfg, $f, $size) = @_;
    my $len = $size eq 'thumb' ? 4_000 : $size eq 'view' ? 30_000
            : $f->{name} =~ /DNG$/ ? $cfg->{raw_size} : $f->{name} =~ /MOV$/ ? 900_000 : $cfg->{jpeg_size};
    # Deterministic content: JPEG/TIFF magic + a repeating pattern seeded by the name.
    my $magic = $f->{name} =~ /DNG$/ ? "II*\0" : "\xFF\xD8\xFF\xE1";
    my $seed = join('', map { chr((ord($_) * 7 + 3) % 256) } split //, "$f->{dir}/$f->{name}/$size");
    my $body = $magic . ($seed x (int($len / length($seed)) + 1));
    return substr($body, 0, $len);
}

sub find_file {
    my ($cfg, $storage, $dir, $name, $deleted) = @_;
    for my $f (card($cfg)) {
        next unless $f->{dir} eq $dir && $f->{name} eq $name;
        next if defined $f->{storage} && defined $storage && $f->{storage} ne $storage;
        next if $deleted->{key($f)};
        return $f;
    }
    return undef;
}
sub key { my $f = shift; join('/', $f->{storage} // '-', $f->{dir}, $f->{name}) }

# ---- HTTP ----
sub respond {
    my ($c, $code, $type, $body, $extra) = @_;
    my %reason = (200 => 'OK', 206 => 'Partial Content', 400 => 'Bad Request', 404 => 'Not Found',
                  405 => 'Method Not Allowed', 416 => 'Range Not Satisfiable', 503 => 'Service Unavailable');
    my $h = "HTTP/1.1 $code " . ($reason{$code} // 'OK') . "\r\nContent-Type: $type\r\nContent-Length: "
          . length($body) . "\r\nConnection: close\r\n" . ($extra // '') . "\r\n";
    print $c $h;
    print $c $body;
}
sub json_ok { my ($c, $obj) = @_; respond($c, 200, 'application/json', $json->encode({errCode => 200, errMsg => 'OK', %$obj})) }
sub json_err { my ($c, $code, $msg) = @_; respond($c, $code, 'application/json', $json->encode({errCode => $code, errMsg => $msg})) }

sub parse_query {
    my %q;
    for (split /&/, shift // '') { my ($k, $v) = split /=/, $_, 2; next unless defined $k; $v //= ''; $v =~ s/\+/ /g; $v =~ s/%([0-9A-Fa-f]{2})/chr hex $1/ge; $q{$k} = $v }
    return %q;
}

sub props_obj {
    my ($s) = @_;
    my $cfg = $s->{config};
    my %p = (model => $cfg->{model}, serialNo => '01234567', firmwareVersion => ($cfg->{model} =~ /GR IV/ ? '1.20' : '2.10'),
             battery => 80, ssid => 'GR_A1B2C3', effect => $s->{effect},
             effectList => [qw(col_standard col_vivid col_monotone col_softMonotone col_hardMonotone col_hiContrastBW col_positiveFilm col_bleachBypass col_retro col_HDRTone col_cinemaYellow col_cinemaGreen col_custom1 col_custom2 col_custom3)],
             exposureMode => 'P');
    $p{storages} = [{name => 'in', equipped => JSON::PP::true, remain => 1000}, {name => 'sd1', equipped => JSON::PP::true, remain => 5000}]
        if $cfg->{model} =~ /GR IV/;
    return \%p;
}

sub handle {
    my ($c) = @_;
    $c->autoflush(1);
    my $req = <$c> // return;
    my ($method, $target) = $req =~ m{^(\w+)\s+(\S+)} or return;
    my %hdr;
    while (my $l = <$c>) { last if $l =~ /^\r?\n$/; $hdr{lc $1} = $2 if $l =~ /^([^:]+):\s*(.*?)\r?\n$/ }
    my $body = '';
    read($c, $body, $hdr{'content-length'}) if $hdr{'content-length'};
    my ($path, $qs) = split /\?/, $target, 2;
    my %q = parse_query($qs);

    my $s = with_state(sub { my $s = shift; $s->{stats}{requests}++; $s });
    my $cfg = $s->{config};

    # Camera "asleep": drop the connection without answering.
    if (($s->{sleep_until} // 0) > time && $path !~ m{^/_mock/}) { close $c; return }

    if ($path eq '/_mock/config' && $method eq 'POST') {
        my $patch = $json->decode($body || '{}');
        with_state(sub { my $s = shift; $s->{config}{$_} = $patch->{$_} for keys %$patch; 1 });
        return json_ok($c, {});
    }
    if ($path eq '/_mock/sleep') {
        my $secs = $q{seconds} // 5;
        with_state(sub { $_[0]{sleep_until} = time + $secs; 1 });
        return json_ok($c, {sleeping => $secs + 0});
    }
    if ($path eq '/_mock/stats') { return json_ok($c, {stats => $s->{stats}, effect => $s->{effect}}) }

    return json_ok($c, {datetime => strftime('%Y-%m-%dT%H:%M:%S', localtime)}) if $path eq '/v1/ping';
    return json_ok($c, props_obj($s)) if $path eq '/v1/props' && $method eq 'GET';

    if ($path eq '/v1/params/camera' && $method eq 'PUT') {
        my %f = parse_query($body);
        if (defined $f{effect}) {
            return json_err($c, 400, 'invalid effect') unless grep { $_ eq $f{effect} } @{props_obj($s)->{effectList}};
            with_state(sub { $_[0]{effect} = $f{effect}; 1 });
            $s->{effect} = $f{effect};
        }
        return json_ok($c, props_obj($s));
    }
    if ($path eq '/v1/device/wlan/finish') { return json_ok($c, {}) }

    if ($path eq '/v1/photos' && $method eq 'GET') {
        my $is4 = $cfg->{model} =~ /GR IV/;
        for my $k (qw(storage storageId)) {
            return json_err($c, 400, "unknown parameter $k") if exists $q{$k} && $k ne $cfg->{storage_param};
        }
        my $want = $q{$cfg->{storage_param}};
        $want = 'sd1' if $is4 && !defined $want;
        my (%dirs, @order);
        for my $f (card($cfg)) {
            next if $s->{deleted}{key($f)};
            next if $is4 && $f->{storage} ne $want;
            push @order, $f->{dir} unless $dirs{$f->{dir}};
            push @{$dirs{$f->{dir}}}, $f->{name};
        }
        return json_ok($c, {dirs => [map { {name => $_, files => $dirs{$_}} } @order]});
    }

    if ($path =~ m{^/v1/photos/([^/]+)/([^/]+)/info$}) {
        my $f = find_file($cfg, $q{$cfg->{storage_param}}, $1, $2, $s->{deleted}) or return json_err($c, 404, 'not found');
        return json_ok($c, {cameraModel => $cfg->{model}, dir => $1, file => $2, size => length(file_bytes($cfg, $f, '')),
                            datetime => '2026-12-13T15:04:05', orientation => 1, aspectRatio => '3:2',
                            av => '2.8', tv => '1/250', sv => '200', xv => "$f->{xv}"});
    }

    if ($path =~ m{^/v1/photos/([^/]+)/([^/]+)$}) {
        my ($dir, $name) = ($1, $2);
        my $f = find_file($cfg, $q{$cfg->{storage_param}}, $dir, $name, $s->{deleted});
        if ($method eq 'DELETE') {
            return respond($c, 404, 'text/plain', 'Not Found') unless $cfg->{delete} && $f;
            with_state(sub { my $s = shift; $s->{deleted}{key($f)} = 1; push @{$s->{stats}{deleted}}, key($f); 1 });
            return json_ok($c, {});
        }
        return json_err($c, 404, 'not found') unless $f;
        my $size = $q{size} // '';
        my $data = file_bytes($cfg, $f, $size);
        return respond($c, 200, 'image/jpeg', $data) if $size;   # previews: no fault injection

        # Full-size download: concurrency limit + faults.
        my $ok = with_state(sub {
            my $s = shift;
            if ($s->{stats}{active} >= $s->{config}{max_conn}) { $s->{stats}{rejected}++; return 0 }
            $s->{stats}{active}++; $s->{stats}{downloads}++;
            $s->{stats}{max_active} = $s->{stats}{active} if $s->{stats}{active} > $s->{stats}{max_active};
            return 1;
        });
        return json_err($c, 503, 'busy') unless $ok;
        my $drop = with_state(sub {
            my $s = shift;
            return 0 unless $s->{config}{drop_count} > 0 && $s->{config}{drop_after} > 0;
            $s->{config}{drop_count}--; $s->{stats}{drops}++;
            return $s->{config}{drop_after};
        });
        my ($start, $code, $extra) = (0, 200, '');
        if ($cfg->{range} && ($hdr{range} // '') =~ /bytes=(\d+)-/) {
            $start = $1;
            if ($start >= length $data) {
                with_state(sub { $_[0]{stats}{active}--; 1 });
                return respond($c, 416, 'text/plain', '', "Content-Range: bytes */" . length($data) . "\r\n");
            }
            $code = 206;
            $extra = "Content-Range: bytes $start-" . (length($data) - 1) . "/" . length($data) . "\r\n";
        }
        my $chunk = substr($data, $start);
        my $type = $name =~ /DNG$/ ? 'image/x-adobe-dng' : $name =~ /MOV$/ ? 'video/quicktime' : 'image/jpeg';
        my %reason = (200 => 'OK', 206 => 'Partial Content');
        print $c "HTTP/1.1 $code $reason{$code}\r\nContent-Type: $type\r\nContent-Length: " . length($chunk)
               . "\r\nConnection: close\r\n$extra\r\n";
        my $sent = 0;
        local $SIG{PIPE} = 'IGNORE';
        while ($sent < length $chunk) {
            my $n = 16384;
            $n = $drop - $sent if $drop && $sent + $n > $drop;
            last if $drop && $n <= 0;
            print $c substr($chunk, $sent, $n) or last;
            $sent += $n;
            sleep($n / $cfg->{rate}) if $cfg->{rate};
        }
        with_state(sub { $_[0]{stats}{active}--; 1 });
        close $c;
        return;
    }
    return respond($c, 404, 'text/plain', 'Not Found');
}

my $server = IO::Socket::INET->new(LocalAddr => $opt{host}, LocalPort => $opt{port}, Listen => 64, ReuseAddr => 1, Proto => 'tcp')
    or die "listen: $!";
$| = 1;
print "PORT ", $server->sockport, "\n";
print STDERR "mock GR camera on http://$opt{host}:", $server->sockport, "/v1 (state $STATE)\n";
$SIG{CHLD} = 'IGNORE';
$SIG{TERM} = $SIG{INT} = sub { exit 0 };
while (1) {
    my $c = $server->accept or next;
    my $pid = fork;
    if (!defined $pid) { close $c; next }
    if ($pid == 0) { close $server; eval { handle($c) }; close $c; POSIX::_exit(0) }
    close $c;
}
