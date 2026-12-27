#!/usr/bin/env perl

use Test2::V0;

# A provider inherited across a fork must not depend on the locks of the
# process that created it. Here the parent holds every lock while the
# child uses the provider: sharing a lock would block the child.

use experimental 'signatures';
use Feature::Compat::Try;
use Mutex;
use POSIX '_exit';

use OpenTelemetry::SDK::Logs::LoggerProvider;
use OpenTelemetry::SDK::Trace::TracerProvider;

# Collects the locks created by the code under test, including the ones
# a child creates for itself.
my @locks;
my $mock = mock Mutex => (
    around => [
        new => sub ( $orig, @args ) {
            push @locks, my $lock = $orig->(@args);
            $lock;
        },
    ],
);

sub status_in_child ($code) {
    $_->lock for @locks;

    my $child = fork // bail_out "cannot fork: $!";

    if ( !$child ) {
        my $ok = 0;
        try {
            local $SIG{ALRM} = sub { die "blocked\n" };
            alarm 3;
            $code->();
            alarm 0;
            $ok = 1;
        }
        catch ($e) { }

        _exit $ok ? 0 : 1;
    }

    waitpid $child, 0;
    my $status = $?;

    $_->unlock for @locks;

    return $status;
}

my $raw = Mutex->new;
isnt status_in_child( sub { $raw->enter( sub { 1 } ) } ), 0,
    'a plain Mutex held by the parent blocks the child';

for (
    [ 'OpenTelemetry::SDK::Trace::TracerProvider', 'tracer' ],
    [ 'OpenTelemetry::SDK::Logs::LoggerProvider',  'logger' ],
) {
    my ( $class, $method ) = @$_;

    @locks = ();
    my $provider = $class->new;
    ok scalar @locks, "$class uses locks";

    is status_in_child( sub { $provider->$method( name => 'child' ) } ), 0,
        "$class->$method does not block in the child";

    is status_in_child( sub { $provider->force_flush->get } ), 0,
        "$class->force_flush does not block in the child";

    ok $provider->$method( name => 'parent' ),
        "$class->$method still works in the parent";
}

done_testing;
