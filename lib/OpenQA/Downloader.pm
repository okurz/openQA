# Copyright SUSE LLC
# SPDX-License-Identifier: GPL-2.0-or-later

package OpenQA::Downloader;
use Mojo::Base -base, -signatures;

use List::Util 'uniq';
use Mojo::Loader 'load_class';
use Mojo::File 'path';
use Mojo::URL;
use OpenQA::Constants 'DOWNLOAD_PERMISSION';
use OpenQA::UserAgent;
use OpenQA::Utils qw(human_readable_size check_df);
use Time::HiRes 'sleep';
use Feature::Compat::Try;
use HTTP::Status qw(:constants);

has attempts => 5;
has [qw(log tmpdir)];
has sleep_time => 5;
has ua => sub { OpenQA::UserAgent->new(max_redirects => 5, max_response_size => 0) };
has res => undef;

sub download ($self, $url, $target, $options = {}) {
    my $tmpdir = path($self->tmpdir);
    try { $tmpdir->make_path }
    catch ($e) { return "Unable to create temporary directory: $e" }
    local $ENV{MOJO_TMPDIR} = $tmpdir;

    my $remaining_attempts = $self->attempts;
    my $log = $self->log;
    my ($code, $err);
    while (1) {
        $options->{on_attempt}->() if $options->{on_attempt};
        ($code, $err) = $self->_get($url, $target, $options);
        return undef unless defined $err;

        --$remaining_attempts;
        # a full disk is not going to recover by retrying
        my $retriable = !defined $code || ($code =~ /^5[0-9]{2}$/ && $code != HTTP_INSUFFICIENT_STORAGE);
        if ($remaining_attempts && $retriable) {
            my $time = $self->sleep_time;
            my $short_error_message = $code ? "Download error $code" : 'Download error';
            $log->info("$short_error_message, waiting $time seconds for next try ($remaining_attempts remaining)");
            sleep $time;
            next;
        }
        $options->{on_failed}->() if $options->{on_failed};
        last;
    }
    return $err;
}

sub _extract_asset ($self, $to_extract, $target) {
    my $cmd;
    if ($to_extract =~ qr/\.tar(\..*)?/) {
        # invoke bsdtar to extract (compressed) tar archives
        try { $target->make_path }
        catch ($e) { return $e }    # uncoverable statement
        $cmd = "bsdtar -x --directory '$target' -f '$to_extract' 2>&1";
    }
    else {
        # invoke bsdcat to extract compressed raw files
        $cmd = "bsdcat '$to_extract' 2>&1 1>'$target'";
    }

    my $stderr = `$cmd`;
    my ($res, $err) = ($?, $!);
    my ($signal, $return_code) = ($res & 127, $res >> 8);
    chomp $stderr and $stderr = ": $stderr" if $stderr;
    return qq{Failed to invoke "$cmd": $err} if $res == -1;    # uncoverable statement
    return qq{Command "$cmd" died with signal $signal$stderr} if $signal;    # uncoverable statement
    return qq{Command "$cmd" exited with non-zero return code $return_code$stderr} if $return_code != 0;
    return undef;
}

sub _check_free_space ($self, $url, $target, $if_none_match) {
    # the response body is spooled to the temporary directory before it is moved to the target; an
    # extracted asset needs more space than the Content-Length of the compressed download
    my $ua = $self->ua;
    my $tx = $ua->build_tx(HEAD => $url);
    # an unchanged asset transfers no body, so its size does not have to fit
    $tx->req->headers->header('If-None-Match' => $if_none_match) if $if_none_match;
    my $res = $ua->start($tx)->res;
    return undef unless $res->is_success;    # the actual download reports problems with the URL
    return undef unless my $length = $res->headers->content_length;
    for my $dir (uniq grep { length } $ENV{MOJO_TMPDIR}, $target->dirname->to_string) {
        my $available;
        try { $available = (check_df($dir))[0] }
        catch ($e) { chomp $e; $self->log->info(qq{Skipping space check for "$dir": $e}) }
        next unless defined $available;
        next if $available >= $length;
        return sprintf 'Not enough space in "%s" for %s: %s available',
          $dir, human_readable_size($length), human_readable_size($available);
    }
    return undef;
}

sub _get ($self, $url, $target, $options) {
    my $ua = $self->ua;
    my $log = $self->log;

    $target = path($target);
    my $file = $target->basename;
    $log->info(qq{Downloading "$file" from "$url"});
    my $if_none_match = $options->{etag} && -e $target ? $options->{etag} : undef;
    if (my $err = $self->_check_free_space($url, $target, $if_none_match)) {
        $log->info($err);
        return (HTTP_INSUFFICIENT_STORAGE, $err);
    }

    # Assets might be deleted by a sysadmin
    my $tx = $ua->build_tx(GET => $url);
    $tx->req->headers->header('If-None-Match' => $if_none_match) if $if_none_match;
    $tx = $ua->start($tx);
    my $res = $tx->res;
    $self->res($res);

    my $code = $res->code;
    my $error = $res->error // {message => 'Unknown error'};
    if (defined $code && $code == HTTP_NOT_MODIFIED) {
        $target->chmod(DOWNLOAD_PERMISSION) if my $exists = -e $target;
        $options->{on_unchanged}->() if $options->{on_unchanged};
        return (undef, $exists ? undef : $error->{message});
    }

    if (!$res->is_success) {
        my $error_message = defined $code ? "$code $error->{message}" : $error->{message};
        my $log_message = qq{Download of "$target" failed: $error_message};
        $log->info($log_message);
        return ($code, $log_message);
    }

    unlink $target;
    $options->{on_downloaded}->() if $options->{on_downloaded};

    my $asset = $res->content->asset;
    my $size = $asset->size;
    my $headers = $res->headers;
    my ($ret, $err);
    if ($size == $headers->content_length) {
        if ($options->{extract}) {
            my $tempfile = path($ENV{MOJO_TMPDIR}, Mojo::URL->new($url)->path->parts->[-1])->to_string;
            $log->info(qq{Extracting "$tempfile" to "$target"});
            $asset->move_to($tempfile);
            $err = $self->_extract_asset($tempfile, $target);
            unlink $tempfile;
            if ($err) {
                $ret = $code;
                $log->error(qq{Extracting "$tempfile" failed: $err});
                try { $target->remove_tree }
                catch ($e) {
                    $log->error("Unable to remove leftovers after failed extraction: $e")    # uncoverable statement
                }
            }
        }
        else {
            $asset->move_to($target);
            $target->chmod(DOWNLOAD_PERMISSION);
        }

        $options->{on_success}->($res) if $options->{on_success};
    }
    else {
        my $header_size = human_readable_size($headers->content_length);
        my $actual_size = human_readable_size($size);
        $err = qq{Size of "$target" differs, expected $header_size but downloaded $actual_size};
        $log->info($err);
    }

    return ($ret, $err);
}

1;
