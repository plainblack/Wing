use strict;
use Test::More;
use URI;
use Wing::Perl;
use Test::TCP;
use HTTP::Server::PSGI;

use_ok 'Wing::ContentFilter';

my $image_uri = URI->new('https://cf.geekdo-static.com/images/geekdo/bgg_cornerlogo.png');
is Wing::ContentFilter::format_image($image_uri), '<img src="https://cf.geekdo-static.com/images/geekdo/bgg_cornerlogo.png" alt="bgg_cornerlogo.png" class="img-responsive">', 'format_image';

my $server_hits = 0;
my $server = Test::TCP->new(code => sub {
    my $port = shift;
    HTTP::Server::PSGI->new(host => '127.0.0.1', port => $port)->run(sub {
        return [200, ['Content-Type' => 'text/html'],
            ['<html><head><meta property="og:title" content="Linked {{x&quot; onmouseover=&quot;y}} page"></head><body></body></html>']];
    });
});
my $link = 'http://127.0.0.1:'.$server->port.'/help';
my $find_link_in_text = "foo $link bar";
{
    my $lwp_calls = 0;
    no warnings qw(redefine once);
    local *LWP::UserAgent::get = sub { $lwp_calls++; die "should not fetch by default" };
    Wing::ContentFilter::find_and_format_uris(\$find_link_in_text, {links => 1});
    is $lwp_calls, 0, 'format_link makes zero outbound HTTP requests by default';
}
is $find_link_in_text, 'foo <a href="'.$link.'" target="_new" rel="noopener" title="Links to external site: 127.0.0.1">'.$link.' <small><span class="glyphicon glyphicon-new-window"></span></small></a> bar', 'can find links embedded in text without fetching titles';

# When explicitly opted in, title fetching enforces SSRF validation, pins IP, and escapes HTML/quotes without running {{ }}
Wing->config->set('content_filter/fetch_link_titles', 1);
{
    my $lwp_calls = 0;
    no warnings qw(redefine once);
    local *LWP::UserAgent::get = sub { $lwp_calls++; die "should not fetch IMDS" };
    my $imds = 'see http://169.254.169.254/latest/meta-data/ here';
    Wing::ContentFilter::find_and_format_uris(\$imds, {links => 1});
    is $lwp_calls, 0, 'opt-in fetch_link_titles still blocks SSRF to metadata IP';
}
Wing->config->set('webhooks/allowed_ports', [80, 443, $server->port]);
my $fetched_link_text = "foo http://linked.example.test:".$server->port."/help bar";
{
    require Wing::Role::Result::WebHook;
    no warnings qw(redefine once);
    local *Wing::Role::Result::WebHook::_resolve_host = sub { return ('127.0.0.1'); };
    local *Wing::Role::Result::WebHook::is_blocked_ip = sub { return 0; };
    Wing::ContentFilter::find_and_format_uris(\$fetched_link_text, {links => 1});
}
Wing->config->delete('webhooks/allowed_ports');
Wing->config->delete('content_filter/fetch_link_titles');
like $fetched_link_text, qr{rel="noopener"}, 'fetched external link has rel="noopener"';
like $fetched_link_text, qr{</small></a>}, 'fetched external link closes small before a';
unlike $fetched_link_text, qr{<a name=}, 'fetched title does not expand {{...}} anchors';
like $fetched_link_text, qr{Linked \{\{x&quot; onmouseover=&quot;y\}\} page}, 'fetched title escapes quotes';
undef $server;

my $ftp_img = 'ftp://internal.example.com/secret.png';
Wing::ContentFilter::find_and_format_uris(\$ftp_img, {images => 1, links => 1});
unlike $ftp_img, qr{<img\b}, 'non-http(s) image URI does not render as <img>';

my $bare_video = 'https://youtu.be and https://vimeo.com';
Wing::ContentFilter::find_and_format_uris(\$bare_video, {youtube => 1, vimeo => 1});
unlike $bare_video, qr{<iframe\b}, 'bare youtu.be and vimeo.com without path do not embed';

my $non_http_links = 'ftp://example.com/file.txt and mailto:user@example.com and tel:+15551234';
ok eval { Wing::ContentFilter::find_and_format_uris(\$non_http_links, {youtube => 1, vimeo => 1, links => 1}); 1 }, 'hostless URIs (mailto:, tel:) do not die';
unlike $non_http_links, qr{<a\b}, 'non-http(s) URIs stay plain text';
like $non_http_links, qr{mailto:user\@example\.com}, 'mailto URI preserved as plain text';
like $non_http_links, qr{tel:\+15551234}, 'tel URI preserved as plain text';

my $bad_anchor = '{{x" onmouseover="alert(1)}} and {{top_1-a}}';
Wing::ContentFilter::format_html(\$bad_anchor);
unlike $bad_anchor, qr{<a[^>]+onmouseover=}, 'invalid {{...}} anchor cannot inject HTML attributes';
like $bad_anchor, qr{\Q{{x" onmouseover="alert(1)}}\E}, 'invalid {{...}} anchor left as plain text';
like $bad_anchor, qr{<a name="top_1-a"></a>}, 'valid {{name}} anchor still renders';

my $bad_yt = 'https://www.youtube.com/watch?v=a%22%20onload%3D%22x';
Wing::ContentFilter::find_and_format_uris(\$bad_yt, {youtube => 1, links => 1});
unlike $bad_yt, qr{<iframe\b}, 'malicious YouTube v= param does not produce iframe';
unlike $bad_yt, qr{onload=}, 'malicious YouTube v= param does not inject attributes';

my $bad_short_yt = 'https://youtu.be/a%22onload%3Dx';
Wing::ContentFilter::find_and_format_uris(\$bad_short_yt, {youtube => 1});
unlike $bad_short_yt, qr{<iframe\b}, 'malicious youtu.be ID does not produce iframe';

my $bad_vimeo = 'https://vimeo.com/123%22onload%3Dx';
Wing::ContentFilter::find_and_format_uris(\$bad_vimeo, {vimeo => 1});
unlike $bad_vimeo, qr{<iframe\b}, 'malicious vimeo ID does not produce iframe';

is Wing::ContentFilter::format_youtube('a" onload="x'), '', 'format_youtube rejects invalid ID directly';
is Wing::ContentFilter::format_vimeo('a" onload="x'), '', 'format_vimeo rejects invalid ID directly';

my $valid_short_yt = 'https://youtu.be/YKmj6LI5pfs';
Wing::ContentFilter::find_and_format_uris(\$valid_short_yt, {youtube => 1});
like $valid_short_yt, qr{<iframe[^>]+src="https://www\.youtube-nocookie\.com/embed/YKmj6LI5pfs\?rel=0"}, 'valid youtu.be ID embeds';
like $valid_short_yt, qr{<iframe\b[^>]* title="YouTube video"}, 'the YouTube frame has an accessible title';

my $valid_vimeo = 'https://vimeo.com/12345678';
Wing::ContentFilter::find_and_format_uris(\$valid_vimeo, {vimeo => 1});
like $valid_vimeo, qr{<iframe[^>]+src="https://player\.vimeo\.com/video/12345678"}, 'valid vimeo ID embeds';
like $valid_vimeo, qr{<iframe\b[^>]* title="Vimeo video"}, 'the Vimeo frame has an accessible title';

my $evil_img_uri = URI->new('https://example.com/img/a%22onerror%3Dalert(1).png');
my $evil_img_html = Wing::ContentFilter::format_image($evil_img_uri);
like $evil_img_html, qr{alt="a&quot;onerror=alert\(1\)\.png"}, 'format_image escapes quotes in alt';
unlike $evil_img_html, qr{"\s*onerror=}, 'format_image prevents attribute breakout';

my $qs_img = 'https://cdn.example.com/a.png?w=100&h=200';
Wing::ContentFilter::format_html(\$qs_img);
Wing::ContentFilter::find_and_format_uris(\$qs_img, {images => 1});
like $qs_img, qr{src="https://cdn\.example\.com/a\.png\?w=100&amp;h=200"}, 'format_image does not double-encode &amp; after format_html';

my $just_a_url = 'https://www.youtube.com/watch?v=YKmj6LI5pfs';
Wing::ContentFilter::find_and_format_uris(\$just_a_url, {youtube => 1});
like $just_a_url, qr{<iframe[^>]+src="https://www\.youtube-nocookie\.com/embed/YKmj6LI5pfs\?rel=0"[^>]* allowfullscreen}, 'a full YouTube URL embeds with fullscreen enabled';

my $text = 'This is <b>bold</b> &
This is <i>italic</i>.';
Wing::ContentFilter::format_html(\$text);
is $text, 'This is &lt;b&gt;bold&lt;/b&gt; &amp;<br>This is &lt;i&gt;italic&lt;/i&gt;.', 'can strip html';

my $hr = 'foo
---
 ---
 foo --- bar
---------
bar';
Wing::ContentFilter::format_html(\$hr);
is $hr, 'foo<br><hr><br><hr><br> foo --- bar<br><hr><br>bar', 'can format horizontal rule';

my $bold = '**bold** or ** bold **
or **bold**, foo, but not **bo
ld**.';
Wing::ContentFilter::format_html(\$bold);
is $bold, '<strong>bold</strong> or <strong> bold </strong><br>or <strong>bold</strong>, foo, but not **bo<br>ld**.', 'can format bold';

my $italic = '__italic__ or __ italic __
or __italic__, foo, but not __ital
ic__.';
Wing::ContentFilter::format_html(\$italic);
is $italic, '<em>italic</em> or <em> italic </em><br>or <em>italic</em>, foo, but not __ital<br>ic__.', 'can format italic';

my $strike = '~~strike~~ or ~~ strike ~~
or ~~strike~~, foo, but not ~~str
ike~~.';
Wing::ContentFilter::format_html(\$strike);
is $strike, '<s>strike</s> or <s> strike </s><br>or <s>strike</s>, foo, but not ~~str<br>ike~~.', 'can format strike';

my $heading = 'foo
# heading 1
##heading2
 ###heading 3 is good
#### head 4
foo # head none
too
#####head5
###### head6
bar';
my $heading2 = $heading;
Wing::ContentFilter::format_html(\$heading, {headings => [1,2,3,4,5,6]});
is $heading, 'foo<h1>heading 1</h1><h2>heading2</h2><h3>heading 3 is good</h3><h4>head 4</h4>foo # head none<br>too<h5>head5</h5><h6>head6</h6>bar', 'can format headings';
Wing::ContentFilter::format_html(\$heading2);
is $heading2, 'foo<br># heading 1<h2>heading2</h2><h3>heading 3 is good</h3><h4>head 4</h4>foo # head none<br>too<h5>head5</h5><h6>head6</h6>bar', 'by default allow levels 2 through 6';

my $too_many_hashes = '#######x';
Wing::ContentFilter::format_html(\$too_many_hashes);
is $too_many_hashes, '<h6>#x</h6>', 'more than six hashes render as an h6 that keeps the extra hashes';

my $empty_heading = "##\nbody";
Wing::ContentFilter::format_html(\$empty_heading);
is $empty_heading, '<h2>body</h2>', 'an empty heading takes the next line as its text';

my $spaced_quote = "foo\n\n> quote";
Wing::ContentFilter::format_html(\$spaced_quote);
is $spaced_quote, 'foo<br><blockquote>quote</blockquote>', 'a quote consumes the blank line before it';

my $spaced_rule = "foo\n\n---\n\nbar";
Wing::ContentFilter::format_html(\$spaced_rule);
is $spaced_rule, 'foo<br><hr><br>bar', 'a rule consumes one adjacent blank line on each side';

my $out_of_range = "foo\n#######heading";
ok eval { Wing::ContentFilter::format_html(\$out_of_range, {headings => [7]}); 1 }, 'a heading level outside 1 through 6 does not die';

my $equals = '= literal text';
Wing::ContentFilter::format_html(\$equals, {headings => [1,2,3,4,5,6]});
is $equals, '= literal text', 'equals signs remain literal text';

my $list = 'foo
bar
 - this is
+ a
- list of epic proportions
-and more
foo
bar';
my $list2 = $list.$list;
Wing::ContentFilter::format_html(\$list);
is $list, 'foo<br>bar<ul><li>this is</li><li>a</li><li>list of epic proportions</li><li>and more</li></ul>foo<br>bar','can format a list';

Wing::ContentFilter::format_html(\$list2);
is $list2, 'foo<br>bar<ul><li>this is</li><li>a</li><li>list of epic proportions</li><li>and more</li></ul>foo<br>barfoo<br>bar<ul><li>this is</li><li>a</li><li>list of epic proportions</li><li>and more</li></ul>foo<br>bar','can format multiple lists';

my $markdown = 'foo [![Alt text](/path/to/img.jpg)](http://example.net/) bar';
Wing::ContentFilter::format_markdown(\$markdown);
is $markdown, '<p>foo <a href="http://example.net/"><img src="/path/to/img.jpg" alt="Alt text" class="img-responsive"></a> bar</p>','can format markdown';

my $entities = 'This > that & those < these';
Wing::ContentFilter::neutralize_html(\$entities);
is $entities, 'This &gt; that &amp; those &lt; these', 'Easy encoding';

done_testing();
