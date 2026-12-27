#!/usr/bin/env perl

use Test2::V0;

# A process that exits without shutting down the processor (as preforking
# servers do when they retire a worker) must not lose the records it had
# already handed to its export child.

use lib 't/lib';
use experimental 'signatures';
use POSIX '_exit';
use Time::HiRes qw( sleep time );

use Local::Exporter::File;
use OpenTelemetry::Processor::Batch;

# The SDK keeps its providers in global state, so their processors are only
# destroyed during global destruction, when it is too late to shut down.
our $processor;

# Runs the code in a forked process that leads its own process group, with
# a processor that will not export on its own during the test. Returns the
# calls made to the exporter, once it has been shut down.
sub calls_after_exit ($code) {
    my $exporter  = Local::Exporter::File->new;
    $processor = OpenTelemetry::Processor::Batch->new(
        batch_size     => 2,
        exporter       => $exporter,
        schedule_delay => 60_000,
    );

    my $pid = fork // bail_out "cannot fork: $!";

    if ( !$pid ) {
        setpgrp;
        $code->();
        _exit 1; # The code is expected to exit
    }

    waitpid $pid, 0;

    my $deadline = time + 10;
    while ( time < $deadline ) {
        last if grep { $_->[0] eq 'shutdown' } $exporter->calls->@*;
        sleep 0.05;
    }

    return $exporter->calls;
}

my @expected = (
    [ export => [ { id => 1 }, { id => 2 } ], T ],
    [ export => [ { id => 3 } ], T ],
    [ 'force_flush' ],
    [ 'shutdown' ],
);

is calls_after_exit( sub {
    $processor->process({ id => $_ }) for 1 .. 3;
    exit;
}), \@expected, 'records are exported after a plain exit';

is calls_after_exit( sub {
    $processor->process({ id => $_ }) for 1 .. 3;
    _exit 0;
}), \@expected, 'records are exported after an _exit';

for my $signal (qw( HUP INT QUIT TERM )) {
    is calls_after_exit( sub {
        $SIG{$signal} = 'DEFAULT';
        $processor->process({ id => $_ }) for 1 .. 3;
        sleep 0.3; # Let the export child finish starting
        kill $signal => -$$;
        sleep 5;
    }), \@expected, "records are exported after the process group gets a SIG$signal";
}

is calls_after_exit( sub {
    my $child = fork // _exit 1;

    if ( !$child ) {
        $processor->process({ id => $_ }) for 1 .. 3;
        exit;
    }

    waitpid $child, 0;
    exit;
}), \@expected, 'records from a nested fork are exported';

done_testing;
