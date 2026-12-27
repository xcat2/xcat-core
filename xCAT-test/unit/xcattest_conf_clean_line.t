#!/usr/bin/env perl
# xcattest reads its -f configuration file one line at a time. It removes the comment and the
# surrounding whitespace from each line, and skips a line with nothing left. A line that keeps
# a '#' reaches the section dispatch, and before the first [Section] header that dispatch
# compares an undefined section type.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;

require xCAT::Test::Conf;

my @cases = (
    [ "#\n",                    '',                 'a bare # leaves nothing' ],
    [ "#   \n",                 '',                 'a # followed by spaces leaves nothing' ],
    [ "  # x\n",                '',                 'an indented comment leaves nothing' ],
    [ "\n",                     '',                 'an empty line leaves nothing' ],
    [ "key=value # trailing\n", 'key=value',        'an inline comment and the space before it are removed' ],
    [ "[Table_site]\n",         '[Table_site]',     'a section header is unchanged' ],
    [ "  master=10.0.0.1  \n",  'master=10.0.0.1',  'a value line loses only its outer whitespace' ],
    [ "OS=alma 10\n",           'OS=alma 10',       'a space inside a value is kept' ],
);

for my $c (@cases) {
    my ($raw, $want, $why) = @$c;
    is( xCAT::Test::Conf::clean_line($raw), $want, $why );
}

is( xCAT::Test::Conf::clean_line(undef), '', 'an undefined line leaves nothing' );

done_testing();
