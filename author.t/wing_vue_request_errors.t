use strict;
use warnings;
use FindBin;
use Test::More;

# Wing has no JavaScript engine in its tests, so this checks the source: an absent response must never be dereferenced.
my $file = "$FindBin::Bin/../public/wing.vue.js";
open my $fh, '<', $file or die "Cannot read $file: $!\n";
my $source = do { local $/; <$fh> };

my $braces = qr/(\{(?:[^{}]++|(?-1))*\})/;
my @handlers;
while ($source =~ /\.catch\(function \(error\) $braces/g) {
    my $body = $1;
    push @handlers, $body if $body =~ /on_error/;
}
ok scalar(@handlers), 'found request error handlers that call on_error';
for my $body (@handlers) {
    my ($first_line) = $body =~ /\n\s*(\S[^\n]*)/;
    unlike $body, qr/error\.response/, "on_error handler does not read error.response itself, so a request with no response cannot throw: $first_line";
    like $body, qr/_wing\.request_error_result\(error, "(?:result|error)"\)/, "on_error handler gets its value from _wing.request_error_result: $first_line";
}

done_testing;
