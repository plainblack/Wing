package Wing::Role::Result::S3Image;

use Moose::Role;
use Wing::Perl;
use Ouch;
use Imager;
use Image::ExifTool;
use Net::Amazon::S3;
use DateTime::Format::HTTP;
use File::Temp qw(tempfile);
use Wing::Util qw/is_in/;

with 'Wing::Role::Result::Field';

requires 's3_bucket_name';
requires 'image_relationship_name';
requires 'max_image_size';
requires 'thumbnail_size';
requires 'local_cache_path';

before wing_finalize_class => sub {
    my ($class) = @_;
    $class->wing_fields(
        metadata => {
            dbic    => { data_type => 'mediumblob', is_nullable => 1, 'serializer_class' => 'JSON', 'serializer_options' => { utf8 => 1 }  },
            view    => 'private',
        },
        filename => {
            dbic 	=> { data_type => 'varchar', size => 255, is_nullable => 0 },
            view	=> 'public',
        },
    );
};

sub has_image_relationship {
    my $self = shift;
    return $self->image_relationship_name eq '-none-' ? 0 : 1;
}

sub image_relationship_id {
    my $self = shift;
    return unless $self->has_image_relationship;
    my $method = $self->image_relationship_name.'_id';
    return $self->$method(@_);
}

sub image_relationship_path {
    my $self = shift;
    if ($self->has_image_relationship) {
        return $self->image_relationship_id.'/';
    }
    return '';
}

sub image_uri {
    my $self = shift;
    return '//s3.amazonaws.com/'.Wing->config->get('aws/'.$self->s3_bucket_name).'/'.$self->image_relationship_path.$self->id.'/'.$self->filename;
}

sub thumbnail_uri {
    my $self = shift;
    return '//s3.amazonaws.com/'.Wing->config->get('aws/'.$self->s3_bucket_name).'/'.$self->image_relationship_path.$self->id.'/thumbnail'.$self->extension;
}

before delete => sub {
    my $self = shift;
    my $s3 = $self->s3;
    my $bucket = $s3->bucket(Wing->config->get('aws/'.$self->s3_bucket_name));
    $bucket->delete_key($self->image_relationship_path.$self->id.'/'.$self->filename) or die $s3->err . ": " . $s3->errstr;
    $bucket->delete_key($self->image_relationship_path.$self->id.'/thumbnail'.$self->extension) or die $s3->err . ": " . $s3->errstr;
};

sub file_size {
    my $self = shift;
    my $size = $self->metadata->{FileSize};
    $size =~ m/^(\d+)\s*(\w+)$/;
    my $value = $1;
    my $units = $2;
    my $multiplier = 1;
    if ($units eq 'MB') {
        $multiplier = 1024 * 1024;
    }
    elsif ($units eq 'kB') {
        $multiplier = 1024;
    }
    return $value * $multiplier;
}

sub file_type {
    my $self = shift;
    return $self->metadata->{FileType};
}

sub extension {
    my $self = shift;
    my $type = lc($self->file_type);
    $type = 'jpg' if $type eq 'jpeg';
    return '.' . $type;
}

# Legacy entry point kept for backward compatibility; callers must verify
# permissions before invoking initialize() since it uploads to S3 immediately.
# Prefer create_from_upload() for all new and user-facing upload routes.
sub initialize {
    my ($class, $related_id, $filename, $path, $noresize) = @_;
    my $log = Wing->log;
    $log->info('Trying to handle upload for '.$path);
    my $self = Wing->db->resultset($class)->new({});
    $self->id(Data::GUID->new->as_string); # want the id and haven't inserted yet
    $self->image_relationship_id($related_id) if $self->has_image_relationship;
    $self->handle_upload($filename, $path, $noresize);
}

sub delete_uploaded_files {
    my ($self) = @_;
    my $filename = $self->filename;
    my $has_type = $self->metadata && ref $self->metadata eq 'HASH' && $self->file_type;
    return unless (defined $filename && length $filename) || $has_type;
    my $s3 = $self->s3;
    my $bucket = $s3->bucket(Wing->config->get('aws/'.$self->s3_bucket_name));
    my $prefix = $self->image_relationship_path.$self->id.'/';
    if (defined $filename && length $filename) {
        eval { $bucket->delete_key($prefix.$filename) };
        Wing->log->error("Failed deleting uploaded S3 file $prefix$filename: $@") if $@;
    }
    if ($has_type) {
        my $thumb_key = $prefix.'thumbnail'.$self->extension;
        eval { $bucket->delete_key($thumb_key) };
        Wing->log->error("Failed deleting uploaded S3 thumbnail $thumb_key: $@") if $@;
    }
}

sub create_from_upload {
    my ($class, $filename, $path, $params, $current_user, $noresize) = @_;
    my $log = Wing->log;
    $log->info('Trying to handle upload for '.$path);
    my %safe_params = %{ $params || {} };
    # Never allow caller-controlled IDs to overwrite or delete another image's S3 keys.
    delete $safe_params{_use_this_id};
    my $self = Wing->db->resultset($class)->new({});
    my $generated_id = Data::GUID->new->as_string;
    $self->id($generated_id); # want the id and haven't inserted yet
    $self->verify_creation_params(\%safe_params, $current_user);
    $self->verify_posted_params(\%safe_params, $current_user);
    $self->id($generated_id);
    unless ($self->can_edit($current_user)) {
        ouch 450, 'Insufficient privileges for '.$self->wing_object_name.'.';
    }
    unless ($self->can_create($current_user)) {
        ouch 450, 'Insufficient privileges to create '.$self->wing_object_name.'.';
    }
    my $uploaded = 0;
    eval {
        $self->handle_upload($filename, $path, $noresize);
        $uploaded = 1;
        $self->insert;
    };
    if (my $err = $@) {
        eval { $self->delete_uploaded_files } if $uploaded || $self->{_s3_upload_attempted};
        die $err;
    }
    return $self;
}

sub verify_image {
    my ($self, $filename, $path) = @_;
    $self->filename($self->fix_filename($filename));
    my $info = Image::ExifTool::ImageInfo($path, [], { Exclude => ['FileName','Directory','FilePermissions']});
    my $meta;
    while ( my ($key, $value) = each %{$info}) {
        next if ref $value;
        $meta->{$key} = $value;
    }
    $self->metadata($meta);
    unless (is_in($meta->{FileType}, ['JPEG','PNG'])) {
        ouch 442, 'File must be a .jpg or .png.';
    }
}

sub handle_upload {
    my ($self, $filename, $path, $noresize) = @_;
    $self->resize_image($path, $filename) unless $noresize;
    $self->verify_image($filename, $path);
    my $thumbnail = $self->generate_thumbnail($path);
    eval {
        $self->upload_file_to_s3($path, $self->filename);
        $self->upload_file_to_s3($thumbnail, 'thumbnail'.$self->extension);
    };
    my $err = $@;
    unlink $thumbnail if defined $thumbnail && -e $thumbnail;
    die $err if $err;
    $self->touch;
    return $self;
}

sub fix_filename {
    my ($self, $filename) = @_;
    $filename =~ s/[^a-z0-9\_\.\-]/-/ximg;
    return $filename;
}

sub read_image {
    my ($self, $path) = @_;
    my $image = Imager->new(file => $path, png_ignore_benign_errors => 1);
    unless ($image) {
        Wing->log->warn('Could not read uploaded image '.$path.': '.Imager->errstr);
        ouch 442, 'This image file could not be read. Save it again as a .jpg or .png and upload it again.';
    }
    return $image;
}

sub generate_thumbnail {
    my ($self, $path) = @_;
    my $image = $self->read_image($path);
    my $max = $self->thumbnail_size;
    my $scaled = $image->scale(xpixels => $max, ypixels => $max, type => 'min') or ouch(500, $image->errstr);
    $image = $scaled;
    my ($fh, $filename) = tempfile(undef, SUFFIX => $self->extension);
    close $fh;
    unless ($image->write(file => $filename)) {
        unlink $filename;
        ouch(500, $image->errstr);
    }
    return $filename;
}

sub resize_image {
    my ($self, $path, $filename) = @_;
    my $image = $self->read_image($path);
    if ($image->getwidth > $self->max_image_size) {
        my $scaled = $image->scale(xpixels => $self->max_image_size) or ouch(500, $image->errstr);
        $image = $scaled;
        $image->write(file => $path) or ouch(500, $image->errstr);
    }
    return $path;
}

has s3 => (
    is      => 'rw',
    lazy    => 1,
    default => sub {
        my $config = Wing->config;
        return Net::Amazon::S3->new(
            aws_access_key_id     => $config->get('aws/access_key'), 
            aws_secret_access_key => $config->get('aws/secret_key'),
            retry                 => 1,
            use_virtual_host      => 0,
        );
    },
);

sub upload_file_to_s3 {
    my ($self, $path, $filename) = @_;
    my $config = Wing->config;
    my %types = (
        PNG     => "image/png",
        JPEG    => "image/jpeg",
    );
    my $type = $types{$self->file_type} || 'application/octet-stream';
    my $s3 = $self->s3;
    my $bucket = $s3->bucket($config->get('aws/'.$self->s3_bucket_name));
    my $log = Wing->log;
    $log->info('Uploading file '.$path.' to S3.');
    $self->{_s3_upload_attempted} = 1;
    my $success = eval { $bucket->add_key_filename(
        $self->image_relationship_path.$self->id.'/'.$filename,
        $path,
        {
            'Content-Type'  => $type,
            'Expires'       => DateTime::Format::HTTP->format_datetime(DateTime->now->add(years=>5)),
            'Cache-Control' => 'max-age=290304000, public', 
            acl_short       => 'public-read',
        }
    ) };
    if ($@) {
        $log->error("Failed uploading $path because: ".$@);
    }
    elsif ($success) {
        return $self;
    }
    else {
        $log->error($s3->err . ": " . $s3->errstr);
    }
    ouch 504, 'Could not connect to file storage system.';
}

around describe => sub {
    my ($orig, $self, %options) = @_;
    my $out = $orig->($self, %options);
    $out->{image_uri} = $self->image_uri;
    $out->{thumbnail_uri} = $self->thumbnail_uri;
    if ($options{include_related_objects}) {
        $out->{metadata} = $self->metadata;
    }
    return $out;
};

sub fetch {
    my $self = shift;
    my $uri = $self->image_uri;
    my $filename = $self->filename;
    my $path = $self->local_cache_path . '/'.$self->id.'/' . $filename;
    unless (-f $path) {
        Wing->log->info('Fetching '.$filename.' from S3');
        my $command = '/usr/bin/curl -S -o '.$path.' --retry 3 --create-dirs --url http:'.$uri;
        Wing->log->debug($command);
        unless (system($command) == 0) {# download with curl so not to eat up too much ram in this process
            Wing->log->error('Could not retrieve file '.$filename.' from S3: '.$!);
            ouch 504, 'Could not retrieve file '.$filename.' from S3: '.$!;
        }
    }
    return $path;
}

1;
