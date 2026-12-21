package Wing::ContentFilter;

use Wing;
use Wing::Perl;
use pQuery;
use Data::OpenGraph;
use LWP::UserAgent;
use Wing::Markdown;
use URI::Find::Delimited;

sub neutralize_html {
    my ($content, $allowed) = @_;
    $allowed //= {};
    ##Decode any existing entities so they don't get double encoded.
    ${$content} =~ s/&gt;/>/g;
    ${$content} =~ s/&lt;/</g;
    ${$content} =~ s/&amp;/&/g;
    ${$content} =~ s/\&/&amp;/g unless $allowed->{entities};            # replace & with &amp; unless we're ok with entities
    ${$content} =~ s/\</&lt;/g;                                         # disable HTML tags
    ${$content} =~ s/\>/&gt;/g;
}

sub neutralize_javascript {
    my ($content) = @_;
    ${$content} =~ s{<\s*/?\s*script.*>}{}sg;
    ${$content} =~ s[function\s*\(.*}][]sg;
}

sub format_markdown {
    my ($content) = @_;
    my $m = Wing::Markdown->new(
        tab_width => 2,
    );
    ${$content} = $m->markdown(${$content});
}

sub format_html {
    my ($content, $allowed) = @_;
    neutralize_html($content);
    unless ($allowed->{with_markdown}) {
        ${$content} =~ s/\*{2}(.*?)\*{2}/<strong>$1<\/strong>/g;            # bold stuff marked with **
    }
    ${$content} =~ s/\_{2}(.*?)\_{2}/<em>$1<\/em>/g;                    # italicize stuff marked with __
    ${$content} =~ s/\~{2}(.*?)\~{2}/<s>$1<\/s>/g;                      # strike through stuff makred with ~~
    ${$content} =~ s/^\s*\&gt;\s*(.*)$/<blockquote>$1<\/blockquote>/gm; # block quote with >
    ${$content} =~ s/\{\{([A-Za-z0-9_\-]+)\}\}/<a name="$1"><\/a>/g;     # in page target
    unless ($allowed->{with_markdown}) {
        ${$content} =~ s/^\s*(\-{3,})\s*$/<hr>/gm;                          # --- creates a horizontal rule
        my @headings = (6,5,4,3,2);                                                 # each = at the start of a line creates H1 through H6 tags
        if (exists $allowed->{headings}) {
           if (ref $allowed->{headings} eq 'ARRAY') {
               @headings = reverse sort @{$allowed->{headings}};
           }
           else {
               warn "Allowed headings should be an array ref of numbers 1 through 6.";
           }
       }
       foreach my $i (@headings) {
           ${$content} =~ s/^\s*\#{\Q$i\E}\s*(.*)$/<h$i>$1<\/h$i>/gm;
       }
       ${$content} =~ s{((?:(\n\s*[+-]))(?s:.+?)(?:\z|\n(?!(\s*[+-]))))}{  # convert lines starting with - or + into bulleted lists
               my $list = "<ul>".$1."</ul>";
               $list =~ s/^\s*[+-]\s*(.*?)$/<li>$1<\/li>/gmr;
       }ge;
       ${$content} =~ s/\n/<br>/g;                                         # convert carriage returns into break tags
       ${$content} =~ s/(<\/(h1|h2|h3|h4|h5|h6|ul|ol|li)>)(<br>)+/$1/g;    # some tags should not be surrounded by break tags
       ${$content} =~ s/(<br>)+(<(h1|h2|h3|h4|h5|h6|ul|ol|li)>)/$2/g;
   }
}

sub format_line_item {
    my ($content) = @_;
    ${$content} =~ s/^\s*[+-]\s*(.*?)$/<li>$1<\/li>/gm;
}

sub find_and_format_uris {
    my ($content, $allowed) = @_;
    my $finder = URI::Find::Delimited->new(
        delimiter_re  => [ '\(', '\)' ], # ignore markdown urls
        ignore_quoted => 1,
        callback => sub {
            my ($opening_delim, $closing_delim, $uri_string, $title, $whitespace) = @_;

            if ($opening_delim) { # we found a markdown url
                return $opening_delim.$uri_string.$whitespace.$title.$closing_delim;
            }

            my $uri = URI->new($uri_string);
            return $uri_string unless $uri->can('host');
            my $host = $uri->host // '';
            my $scheme = lc($uri->scheme // '');
            my $path = $uri->path // '';

            # normal youtube
            if ($allowed->{youtube} && $host eq 'www.youtube.com') {
                if ($path eq '/watch') {
                    my %params = $uri->query_form;
                    return format_youtube($params{v}) if is_video_id($params{v});
                }
                elsif ($path =~ m{\A/v/([\w\-]+)}xms) {
                    return format_youtube($1) if is_video_id($1);
                }
                if ($allowed->{links}) {
                    return format_link($uri);
                }
                else {
                    return $uri->as_string;
                }
            }

            # short youtube
            elsif ($allowed->{youtube} && $host eq 'youtu.be' && $path =~ m{\A/([\w\-]+)\z}) {
                return format_youtube($1);
            }

            # vimeo
            elsif ($allowed->{vimeo} && $host eq 'vimeo.com' && $path =~ m{\A/([\w\-]+)\z}) {
                return format_vimeo($1);
            }

            # images (restrict to http/https schemes)
            elsif ($allowed->{images} && ($scheme eq 'http' || $scheme eq 'https') && $path =~ m/(\.jpg|\.jpeg|\.gif|\.png)$/i) {
                return format_image($uri);
            }

            # links
            elsif ($allowed->{links}) {
                return format_link($uri);
            }

            # just put the uri back into the text
            else {
                return $uri->as_string;
            }
        },
    );
    my @segments = split m{(<a\b[^>]*>.*?</a>)}is, ${$content};
    my $urls_found = 0;
    foreach my $segment (@segments) {
        next if $segment =~ m{\A<a\b[^>]*>.*?</a>\z}is;
        $urls_found += $finder->find(\$segment);
    }
    ${$content} = join '', @segments;
    return $urls_found;
}

sub escape_attribute {
    my ($value) = @_;
    return '' unless defined $value;
    $value =~ s/&/&amp;/g;
    $value =~ s/"/&quot;/g;
    $value =~ s/'/&#39;/g;
    $value =~ s/</&lt;/g;
    $value =~ s/>/&gt;/g;
    return $value;
}

sub _escape_url {
    my ($url) = @_;
    return '' unless defined $url;
    $url =~ s/&(?!amp;|lt;|gt;|quot;|#39;)/&amp;/g;
    $url =~ s/"/&quot;/g;
    $url =~ s/'/&#39;/g;
    $url =~ s/</&lt;/g;
    $url =~ s/>/&gt;/g;
    return $url;
}

sub is_video_id {
    my ($id) = @_;
    return defined $id && $id =~ m/\A[\w\-]+\z/;
}

sub fetch_link_title {
    my ($uri) = @_;
    require Wing::Role::Result::WebHook;
    my $resolved = eval { Wing::Role::Result::WebHook::validate_callback_uri($uri->as_string) };
    if ($@ || !$resolved) {
        return undef;
    }
    my %ua_opts = (
        timeout           => 5,
        max_redirect      => 0,
        protocols_allowed => ['http', 'https'],
    );
    if ($resolved->{scheme} eq 'https') {
        $ua_opts{ssl_opts} = {
            verify_hostname   => 1,
            SSL_hostname      => $resolved->{host},
            SSL_verifycn_name => $resolved->{host},
        };
    }
    my $ua = LWP::UserAgent->new(%ua_opts);
    my $target_uri = $resolved->{uri}->clone;
    $target_uri->host($resolved->{ip});
    my $host_header = $resolved->{host} =~ /:/ ? '['.$resolved->{host}.']' : $resolved->{host};
    $host_header .= ':'.$resolved->{port} if $resolved->{port} != $resolved->{uri}->default_port;
    # have to send a BS user agent so stupid web sites like gamesalute.com don't block us
    my $response = $ua->get(
        $target_uri->as_string,
        Host              => $host_header,
        Accept            => 'text/html;q=0.9,*/*;q=0.8',
        'Accept-Encoding' => 'gzip, deflate',
        'Accept-Language' => 'en-us',
        'User-Agent'      => 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_7_5) AppleWebKit/536.28.10 (KHTML, like Gecko) Version/6.0.3 Safari/536.28.10 WingBot',
        'Cache-Control'   => 'max-age=0',
    );
    if ($response->is_success && ($response->header('Content-Type') // '') =~ m{^text/html}xms) {
        my $og = Data::OpenGraph->parse_string($response->decoded_content);
        my $title = $og->property('title');
        unless ($title) {
            $title = pQuery($response->decoded_content)->find('title')->html();
        }
        if (defined $title && length $title) {
            neutralize_html(\$title);
            $title =~ s/"/&quot;/g;
            return $title;
        }
    }
    else {
        warn $response->status_line;
    }
    return undef;
}

sub format_link {
    my $uri = shift;
    my $scheme = lc($uri->scheme // '');
    return $uri->as_string unless $scheme eq 'http' || $scheme eq 'https';
    my $url = _escape_url($uri->as_string);
    my $title;
    if (Wing->config->get('content_filter/fetch_link_titles')) {
        $title = fetch_link_title($uri);
    }
    $title = $url unless defined $title && length $title;
    my $host = $uri->host // '';
    if ($host eq (Wing->config->get('sitename') // '')) {
        return sprintf '<a href="%s">%s</a>', $url, $title;
    }
    else {
        return sprintf '<a href="%s" target="_new" rel="noopener" title="Links to external site: %s">%s <small><span class="glyphicon glyphicon-new-window"></span></small></a>', $url, escape_attribute($host), $title;
    }
}

sub format_image {
    my $uri = shift;
    my $scheme = lc($uri->scheme // '');
    return $uri->as_string unless $scheme eq 'http' || $scheme eq 'https';
    my @segments = $uri->path_segments;
    my $alt = escape_attribute($segments[-1]);
    my $url = _escape_url($uri->as_string);
    return '<img src="'.$url.'" alt="'.$alt.'" class="img-responsive">';
}

sub format_youtube {
    my $id = shift;
    return '' unless is_video_id($id);
    return q{<div class="embed-responsive embed-responsive-16by9"><iframe class="youtube_video embed-responsive-item" src="https://www.youtube-nocookie.com/embed/}.$id.q{?rel=0" allowfullscreen></iframe></div>};
}

sub format_vimeo {
    my $id = shift;
    return '' unless is_video_id($id);
    return q{<div class="embed-responsive embed-responsive-16by9"><iframe class="vimeo_video embed-responsive-item" src="https://player.vimeo.com/video/}.$id.q{"></iframe></div>};
}

1;
