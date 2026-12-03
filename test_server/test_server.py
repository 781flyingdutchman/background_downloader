from flask import Flask, request, Response, send_from_directory, redirect, jsonify, stream_with_context
import time
import select
import socket
import os
import json
import logging
import threading
import signal

app = Flask(__name__)

# Configure logging
logging.basicConfig(level=logging.INFO)
logger = logging.getLogger(__name__)

# Configuration for file delays (total duration in seconds)
FILE_DELAYS = {
    '5MB-test.ZIP': 1.0,
    '57MB-test.ZIP': 10.0,
    '1MB-test.bin': 0.5
}

FILES_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), 'files')

def ensure_test_files():
    """Ensures test files directory and test files exist."""
    import shutil
    os.makedirs(FILES_DIR, exist_ok=True)
    assets_dir = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), 'example', 'assets')
    test_files = {
        '1MB-test.bin': 1024 * 1024,
        '5MB-test.ZIP': 6207471,
        '57MB-test.ZIP': 59673498
    }
    for filename, size in test_files.items():
        filepath = os.path.join(FILES_DIR, filename)
        assetpath = os.path.join(assets_dir, filename)
        if os.path.exists(assetpath) and os.path.getsize(assetpath) == size:
            if not os.path.exists(filepath) or os.path.getsize(filepath) != size:
                shutil.copyfile(assetpath, filepath)
        elif not os.path.exists(filepath) or os.path.getsize(filepath) != size:
            with open(filepath, 'wb') as f:
                remaining = size
                chunk_size = 1024 * 1024
                while remaining > 0:
                    write_size = min(remaining, chunk_size)
                    f.write(os.urandom(write_size))
                    remaining -= write_size

ensure_test_files()


def get_json_data(request):
    """
    Attempts to get JSON data from the request.
    References request.json (if content-type is correct)
    or tries to load from request.data.
    """
    if request.is_json:
        return request.json
    
    try:
        # Try to parse data as JSON even if header is missing
        if request.data:
            return json.loads(request.data.decode('utf-8'))
    except:
        pass
    return None

@app.route('/')
def index():
    # Return a response without Content-Length, as text/html utf-8
    def generate():
        yield "Local Test Server Running"
    return Response(stream_with_context(generate()), mimetype='text/html')

@app.route('/shutdown', methods=['POST'])
def shutdown():
    """Shuts down the server."""
    shutdown_func = request.environ.get('werkzeug.server.shutdown')
    if shutdown_func:
        shutdown_func()
    else:
        threading.Timer(0.2, lambda: os.kill(os.getpid(), signal.SIGTERM)).start()
    return "Server shutting down..."

# ... (fail, echo_post, echo_get, redirect, upload_file, upload_binary unchanged)
# Note: I need to target specific chunks to avoid overwriting too much or duplicating.
# Let's break this down.

@app.route('/fail')
def fail():
    # Attempt to return "FORBIDDEN" as the reason phrase.
    resp = Response("Not authorized", status=403)
    resp.status = "403 FORBIDDEN" 
    return resp

@app.route('/echo_post', methods=['POST'])
def echo_post():
    """
    Echos back the request metadata and data in a dict
    """
    args = request.args.to_dict()
    data = request.data.decode('utf-8')
    json_value = get_json_data(request)
    headers = dict(request.headers)
    
    response_map = {
        'args': args,
        'data': data,
        'json': json_value,
        'headers': headers
    }
    return Response(json.dumps(response_map), mimetype='application/json')

@app.route('/echo_get', methods=['GET', 'PATCH'])
def echo_get():
    """
    Echos back the request metadata if parameter json is false,
    otherwise will return a static dict as JSON
    """
    args = request.args.to_dict()
    headers = dict(request.headers)
    response_map = {
        'args': args,
        'headers': headers
    }
    
    if request.method == 'PATCH':
        response_map['isPatch'] = True

    if request.args.get('json') == 'true':
        return Response(json.dumps(response_map), mimetype='application/json')
    else:
        return Response(f'{response_map}') # Return string representation as per original logic

@app.route('/redirect')
def redirect_endpoint():
    """
    Redirects to /echo_get with argument redirected=true.
    Optional count argument allows chaining multiple redirects.
    """
    if 'count' not in request.args:
        return redirect('/echo_get?redirected=true')
    count = int(request.args.get('count'))
    hops = int(request.args.get('hops', 0)) + 1
    if count > 1:
        return redirect(f'/redirect?count={count - 1}&hops={hops}')
    return redirect(f'/echo_get?redirected=true&hops={hops}')

@app.route('/upload_file', methods=['POST'])
def upload_file():
    """
    Testing endpoint for a multipart/form-data file upload
    """
    logger.info(f'Content-Type={request.content_type}')
    logger.info(f'Content-Length={request.content_length}')
    
    if "file" not in request.files:
         return Response('No file', 404)

    file = request.files.get("file")
    logger.info(f'Filename={file.filename}')
    
    fields = request.form.to_dict()
    json_data = json.dumps(fields)
    logger.info(f'Fields={json_data}')
    return Response(json_data, mimetype='application/json')

@app.route('/upload_binary', methods=['POST'])
def upload_binary():
    """
    Returns the file body, or the length if > 100 characters.
    Delays the read to simulate slow upload.
    """
    chunk_size = 1024 # Use small chunk size to ensure we loop a few times
    data = bytearray()
    
    # We sleep per chunk.
    
    while True:
        chunk = request.stream.read(chunk_size)
        if not chunk:
            break
        data.extend(chunk)
        time.sleep(0.05) # Sleep 50ms per 1KB chunk
        
    data_bytes = bytes(data)
    data_len = len(data_bytes)
    logger.info(f'Body length={data_len}')
    
    if data_len < 100:
        return Response(data_bytes.decode("utf-8"))
    else:
        return Response(f'{data_len}')

# /upload_hold requests whose client is still connected, and the most at once
# since the last /upload_concurrency request
upload_lock = threading.Lock()
active_uploads = {}
max_uploads_in_flight = 0

def client_closed(sock):
    """
    Returns True if the client has closed its end of the connection.
    """
    try:
        readable, _, _ = select.select([sock], [], [], 0)
        return bool(readable) and sock.recv(1, socket.MSG_PEEK) == b''
    except OSError:
        return True

def _prune_closed_uploads():
    """
    Removes entries from `active_uploads` whose socket has already closed.
    Caller must hold `upload_lock`.
    """
    closed = [
        tok for tok, s in active_uploads.items()
        if s is not None and client_closed(s)
    ]
    for tok in closed:
        active_uploads.pop(tok, None)

@app.route('/upload_hold', methods=['POST'])
def upload_hold():
    """
    Reads the body, then holds the response for `seconds` (default 15), or
    until the client disconnects. The upload counts as in flight while the
    client is connected, so a client that gives up early stops counting even
    if its body was already sent. Returns the body length.
    """
    global max_uploads_in_flight
    seconds = float(request.args.get('seconds', '15'))
    sock = request.environ.get('werkzeug.socket')
    token = object()
    with upload_lock:
        _prune_closed_uploads()
        active_uploads[token] = None
        max_uploads_in_flight = max(max_uploads_in_flight, len(active_uploads))
    try:
        data_len = len(request.get_data())
        with upload_lock:
            if token in active_uploads:
                active_uploads[token] = sock
        deadline = time.time() + seconds
        while True:
            remaining = deadline - time.time()
            if remaining <= 0:
                break
            if sock is None:
                time.sleep(min(0.05, remaining))
                continue
            select.select([sock], [], [], min(0.2, remaining))
            if client_closed(sock):
                break
    finally:
        with upload_lock:
            active_uploads.pop(token, None)
    logger.info(f'Held upload, body length={data_len}')
    return Response(f'{data_len}')

@app.route('/upload_concurrency', methods=['GET'])
def upload_concurrency():
    """
    Returns the most /upload_hold requests in flight at once since the last
    call, and resets that maximum to the number in flight now.
    """
    global max_uploads_in_flight
    with upload_lock:
        _prune_closed_uploads()
        result = max_uploads_in_flight
        max_uploads_in_flight = len(active_uploads)
    return Response(f'{result}')

@app.route('/upload_multi', methods=['POST'])
def upload_multi():
    """
    Testing endpoint for a multipart/form-data multi-file upload
    """
    files_received = request.files.keys()
    logger.info(f'Files={list(files_received)}')
    
    fields = request.form.to_dict()
    json_data = json.dumps(fields)
    logger.info(f'Fields={json_data}')
    return Response(json_data, mimetype='application/json')

@app.route('/get', methods=['GET', 'HEAD'])
def httpbin_get():
    """Mimics httpbin.org/get"""
    response_map = {
        'args': request.args.to_dict(),
        'headers': dict(request.headers),
        'origin': request.remote_addr,
        'url': request.url
    }
    return jsonify(response_map)

@app.route('/post', methods=['POST'])
def httpbin_post():
    """Mimics httpbin.org/post"""
    json_data = get_json_data(request)
    form_data = request.form.to_dict()
    
    response_map = {
        'args': request.args.to_dict(),
        'data': request.data.decode('utf-8'),
        'files': {}, 
        'form': form_data,
        'headers': dict(request.headers),
        'json': json_data,
        'origin': request.remote_addr,
        'url': request.url
    }
    return jsonify(response_map)

@app.route('/put', methods=['PUT'])
def httpbin_put():
    """Mimics httpbin.org/put"""
    json_data = get_json_data(request)
    form_data = request.form.to_dict()

    response_map = {
        'args': request.args.to_dict(),
        'data': request.data.decode('utf-8') if not json_data and not form_data else "",
        'files': {},
        'form': form_data,
        'headers': dict(request.headers),
        'json': json_data,
        'origin': request.remote_addr,
        'url': request.url
    }
    return jsonify(response_map)

@app.route('/patch', methods=['PATCH'])
def httpbin_patch():
    """Mimics httpbin.org/patch"""
    json_data = get_json_data(request)
    form_data = request.form.to_dict()

    response_map = {
        'args': request.args.to_dict(),
        'data': request.data.decode('utf-8') if not json_data and not form_data else "",
        'files': {},
        'form': form_data,
        'headers': dict(request.headers),
        'json': json_data,
        'origin': request.remote_addr,
        'url': request.url
    }
    return jsonify(response_map)

@app.route('/delete', methods=['DELETE'])
def httpbin_delete():
    """Mimics httpbin.org/delete"""
    json_data = get_json_data(request)
    form_data = request.form.to_dict()

    response_map = {
        'args': request.args.to_dict(),
        'data': request.data.decode('utf-8') if not json_data and not form_data else "",
        'files': {},
        'form': form_data,
        'headers': dict(request.headers),
        'json': json_data,
        'origin': request.remote_addr,
        'url': request.url
    }
    return jsonify(response_map)


@app.route('/cookies', methods=['GET'])
def httpbin_cookies():
    """Mimics httpbin.org/cookies"""
    return jsonify({'cookies': request.cookies})

@app.route('/status/<int:code>')
def status_endpoint(code):
    """Mimics httpbin.org/status/<code>"""
    resp = Response(status=code)
    # Add reason phrases if needed/custom
    if code == 403:
        resp.status = "403 FORBIDDEN"
    elif code == 400:
        resp.status = "400 BAD REQUEST"
    return resp

@app.route('/refresh', methods=['POST'])
def refresh():
    """
    Returns JSON with new_access_token and expires_in
    """
    response_map = {
        'args': request.args.to_dict(),
        'headers': dict(request.headers),
        'post_body': request.json,
        'access_token': 'new_access_token',
        'expires_in': 3600
    }
    return Response(json.dumps(response_map), mimetype='application/json')

@app.route('/files/<path:filename>')
def serve_file(filename):
    """
    Serves files with a controlled delay, streaming the content.
    Supports partial content (Range requests).
    """
    file_path = os.path.join(FILES_DIR, filename)
    if not os.path.exists(file_path):
        return Response("File not found", 404)

    total_size = os.path.getsize(file_path)
    chunk_size = 64 * 1024 # 64KB
    
    # Range handling
    range_header = request.headers.get('Range', None)
    start_byte = 0
    end_byte = total_size - 1
    status_code = 200

    if range_header:
        try:
            # Parse 'bytes=start-end'
            range_val = range_header.replace('bytes=', '')
            parts = range_val.split('-')
            
            # Suffix range: bytes=-N (last N bytes)
            if parts[0] == '' and len(parts) > 1 and parts[1]:
                suffix_length = int(parts[1])
                start_byte = total_size - suffix_length
                end_byte = total_size - 1
            else:
                if parts[0]:
                    start_byte = int(parts[0])
                if len(parts) > 1 and parts[1]:
                    end_byte = int(parts[1])
                # Cap end byte
                if end_byte >= total_size:
                    end_byte = total_size - 1
            
            status_code = 206
        except Exception as e:
            logger.error(f"Error parsing range header: {e}")
            pass

    # Ensure start is before end
    if start_byte > end_byte:
         return Response("Requested Range Not Satisfiable", 416)

    content_length = end_byte - start_byte + 1
    
    target_duration = float(request.args.get('duration', FILE_DELAYS.get(filename, 0)))
    
    # Check for no_content_length flag
    no_content_length = request.args.get('no_content_length') == 'true'

    def generate():
        with open(file_path, 'rb') as f:
            f.seek(start_byte)
            bytes_to_send = content_length
            
            # Calculate chunks for the *requested range*
            num_chunks = (bytes_to_send + chunk_size - 1) // chunk_size
            
            # Delay per chunk
            delay_per_chunk = 0
            if target_duration > 0 and num_chunks > 0:
                delay_per_chunk = target_duration / num_chunks
            
            logger.info(f"Serving {filename} (Range: {start_byte}-{end_byte}, {content_length} bytes) in {num_chunks} chunks with {delay_per_chunk:.4f}s delay/chunk")

            while bytes_to_send > 0:
                read_size = min(chunk_size, bytes_to_send)
                chunk = f.read(read_size)
                if not chunk:
                    break
                yield chunk
                bytes_to_send -= len(chunk)
                if delay_per_chunk > 0:
                    time.sleep(delay_per_chunk)

    # Generate a simple ETag based on file size and last modified time
    # or a hash of the file path.
    file_stat = os.stat(file_path)
    etag = f'"{int(file_stat.st_mtime)}-{file_stat.st_size}"'
    last_modified = time.strftime('%a, %d %b %Y %H:%M:%S GMT', time.gmtime(file_stat.st_mtime))
    headers = {
        'Accept-Ranges': 'bytes',
        'ETag': etag,
        'Last-Modified': last_modified
    }
    
    if not no_content_length:
        headers['Content-Length'] = str(content_length)

    # optionally send the Accept-Ranges header name in lowercase, as HTTP/2 does
    if request.args.get('lowercase_accept_ranges') == 'true':
        headers['accept-ranges'] = headers.pop('Accept-Ranges')

    if status_code == 206:
        headers['Content-Range'] = f'bytes {start_byte}-{end_byte}/{total_size}'

    # Content-Disposition with filename
    headers['Content-Disposition'] = f'attachment; filename={filename}'

    # Mime Type
    if filename.lower().endswith('.zip'):
        headers['Content-Type'] = 'application/zip'
    else:
        headers['Content-Type'] = 'application/octet-stream'
    
    return Response(stream_with_context(generate()), status=status_code, headers=headers)

@app.route('/response-headers')
def response_headers():
    """
    Echoes back the query parameters as headers.
    Used for 'Set-Cookie' testing.
    """
    resp = Response("Headers set")
    for key, value in request.args.items():
        resp.headers[key] = value
    return resp

@app.route('/delay/<int:seconds>', methods=['GET', 'POST', 'HEAD'])
def delay(seconds):
    """
    Delays the response for `seconds` before sending headers.
    """
    time.sleep(seconds)
    return Response(f"Delayed {seconds}s", mimetype='text/plain')

callback_events_lock = threading.Lock()
callback_events = []

@app.route('/callback_event', methods=['POST'])
def record_callback_event():
    """
    Records a callback lifecycle event from integration/E2E drivers.
    """
    data = get_json_data(request) or {}
    data['server_time'] = time.time()
    with callback_events_lock:
        callback_events.append(data)
    logger.info(f'Callback event: {data}')
    return jsonify({'ok': True}), 200

@app.route('/callback_events', methods=['GET', 'DELETE'])
def get_callback_events():
    """
    Returns recorded callback events (optionally clearing when ?clear=true or DELETE).
    """
    if request.method == 'DELETE':
        with callback_events_lock:
            callback_events.clear()
        return jsonify({'cleared': True}), 200
    clear = request.args.get('clear') == 'true'
    with callback_events_lock:
        events = list(callback_events)
        if clear:
            callback_events.clear()
    return jsonify(events), 200

@app.route('/callback_events/clear', methods=['POST'])
def clear_callback_events():
    """
    Clears recorded callback events.
    """
    with callback_events_lock:
        callback_events.clear()
    return jsonify({'cleared': True}), 200


hls_lock = threading.Lock()
hls_seen_fail_once = set()


@app.route('/hls/reset', methods=['POST'])
def hls_reset():
    """Clears transient fail_once state for HLS tests."""
    with hls_lock:
        hls_seen_fail_once.clear()
    return jsonify({'reset': True}), 200


@app.route('/hls/master.m3u8', methods=['GET'])
def hls_master_playlist():
    """Serves a two-variant HLS master playlist."""
    forward_keys = ('segments', 'delay', 'fail_once', 'encrypted', 'init_map', 'live', 'size')
    forwarded = {k: request.args[k] for k in forward_keys if k in request.args}

    def variant_url(variant_name):
        params = dict(forwarded)
        params['variant'] = variant_name
        query = '&'.join(f'{k}={v}' for k, v in params.items())
        return f'playlist.m3u8?{query}'

    content = (
        '#EXTM3U\n'
        '#EXT-X-VERSION:3\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360,CODECS="avc1.4d401e,mp4a.40.2"\n'
        f'{variant_url("low")}\n'
        '#EXT-X-STREAM-INF:BANDWIDTH=2400000,RESOLUTION=1280x720,CODECS="avc1.4d401f,mp4a.40.2"\n'
        f'{variant_url("high")}\n'
    )
    return Response(content, status=200, mimetype='application/vnd.apple.mpegurl')


@app.route('/hls/playlist.m3u8', methods=['GET'])
def hls_media_playlist():
    """Serves a deterministic HLS media playlist with configurable options."""
    variant = request.args.get('variant', 'high')
    num_segments = int(request.args.get('segments', '4'))
    delay = request.args.get('delay')
    fail_once = request.args.get('fail_once')
    encrypted = request.args.get('encrypted') == 'true'
    init_map = request.args.get('init_map') == 'true'
    live = request.args.get('live') == 'true'
    size = request.args.get('size')

    durations = [2.0, 3.0, 2.0, 3.0]
    lines = [
        '#EXTM3U',
        '#EXT-X-VERSION:7' if init_map else '#EXT-X-VERSION:3',
        '#EXT-X-TARGETDURATION:4',
        '#EXT-X-MEDIA-SEQUENCE:0',
    ]
    if not live:
        lines.append('#EXT-X-PLAYLIST-TYPE:VOD')
    if encrypted:
        lines.append('#EXT-X-KEY:METHOD=AES-128,URI="key.bin"')
    if init_map:
        lines.append('#EXT-X-MAP:URI="init.mp4"')

    for idx in range(num_segments):
        dur = durations[idx % len(durations)]
        lines.append(f'#EXTINF:{dur:.1f},segment {idx}')
        params = [f'variant={variant}']
        if delay is not None:
            params.append(f'delay={delay}')
        if size is not None:
            params.append(f'size={size}')
        if idx == 0 and fail_once:
            params.append(f'fail_once={fail_once}')
        query = '&'.join(params)
        lines.append(f'segment_{idx}.ts?{query}')

    if not live:
        lines.append('#EXT-X-ENDLIST')

    return Response('\n'.join(lines) + '\n', status=200, mimetype='application/vnd.apple.mpegurl')


@app.route('/hls/segment_<int:idx>.ts', methods=['GET'])
def hls_segment(idx):
    """Serves a deterministic HLS segment with optional Range, delay, and fail_once."""
    fail_key = request.args.get('fail_once')
    if fail_key:
        with hls_lock:
            first_failure = fail_key not in hls_seen_fail_once
            if first_failure:
                hls_seen_fail_once.add(fail_key)
        if first_failure:
            return Response(f'Transient failure for {fail_key}', status=500, mimetype='text/plain')

    variant = request.args.get('variant', 'high')
    size = int(request.args.get('size', '4096'))
    delay = float(request.args.get('delay', '0'))

    prefix = f'SEG-{idx:04d}-{variant}:'.encode('ascii')
    fill_len = max(0, size - len(prefix))
    payload = prefix + bytes([(idx % 251)] * fill_len)
    total_size = len(payload)

    range_header = request.headers.get('Range')
    status_code = 200
    start_byte = 0
    end_byte = total_size - 1
    if range_header:
        match = re.search(r'bytes=(\d+)-(\d*)', range_header)
        if match:
            start_byte = int(match.group(1))
            if match.group(2):
                end_byte = min(int(match.group(2)), total_size - 1)
            if start_byte > end_byte or start_byte >= total_size:
                return Response('Requested Range Not Satisfiable', status=416)
            status_code = 206

    sliced = payload[start_byte:end_byte + 1]
    headers = {
        'Accept-Ranges': 'bytes',
        'Content-Length': str(len(sliced)),
    }
    if status_code == 206:
        headers['Content-Range'] = f'bytes {start_byte}-{end_byte}/{total_size}'

    def generate():
        chunk_count = 4
        if delay <= 0 or len(sliced) < chunk_count:
            if delay > 0:
                time.sleep(delay)
            yield sliced
            return
        step = max(1, len(sliced) // chunk_count)
        per_chunk_delay = delay / chunk_count
        for offset in range(0, len(sliced), step):
            time.sleep(per_chunk_delay)
            yield sliced[offset:offset + step]

    return Response(stream_with_context(generate()), status=status_code, headers=headers, mimetype='video/mp2t')


@app.route('/hls/key.bin', methods=['GET'])
def hls_key():
    """Serves a deterministic 16-byte encryption key."""
    return Response(bytes(range(16)), status=200, mimetype='application/octet-stream')


@app.route('/hls/init.mp4', methods=['GET'])
def hls_init_map():
    """Serves a deterministic fMP4 init segment header."""
    return Response(b'FTYP-INIT-HEADER', status=200, mimetype='video/mp4')


dash_lock = threading.Lock()
dash_seen_fail_once = set()


@app.route('/dash/reset', methods=['POST'])
def dash_reset():
    """Clears transient fail_once state for DASH tests."""
    with dash_lock:
        dash_seen_fail_once.clear()
    return jsonify({'reset': True}), 200


@app.route('/dash/manifest.mpd', methods=['GET'])
def dash_manifest():
    """Serves a configurable static or dynamic MPEG-DASH MPD manifest."""
    from xml.sax.saxutils import escape as xml_escape

    mode = request.args.get('mode', 'template')
    num_segments = int(request.args.get('segments', '4'))
    include_audio = request.args.get('audio', 'true') == 'true'
    dynamic = request.args.get('dynamic') == 'true'
    encrypted = request.args.get('encrypted') == 'true'
    delay = request.args.get('delay')
    fail_once = request.args.get('fail_once')
    size = request.args.get('size')

    params = []
    if delay is not None:
        params.append(f'delay={delay}')
    if size is not None:
        params.append(f'size={size}')
    if fail_once:
        params.append(f'fail_once={fail_once}')
    query = ('?' + '&'.join(params)) if params else ''
    escaped_query = xml_escape(query, {'"': '&quot;', "'": '&apos;'})

    mpd_type = 'dynamic' if dynamic else 'static'
    total_seconds = num_segments * 2
    protection_xml = (
        '      <ContentProtection schemeIdUri="urn:mpeg:dash:mp4protection:2011" '
        'value="cenc" default_KID="12345678-1234-1234-1234-123456789012"/>\n'
        if encrypted
        else ''
    )

    def rep_media_xml(rep_id):
        if mode == 'list':
            seg_lines = [
                '        <SegmentList timescale="1000" duration="2000">',
                f'          <Initialization sourceURL="init_{rep_id}.mp4"/>',
            ]
            for idx in range(num_segments):
                seg_lines.append(
                    f'          <SegmentURL media="seg_{rep_id}_{idx:04d}.m4s{escaped_query}"/>'
                )
            seg_lines.append('        </SegmentList>')
            return '\n'.join(seg_lines)
        if mode == 'timeline':
            return (
                f'        <SegmentTemplate timescale="1000" startNumber="0" '
                f'initialization="init_{rep_id}.mp4" '
                f'media="seg_$RepresentationID$_$Number%04d$.m4s{escaped_query}">\n'
                f'          <SegmentTimeline>\n'
                f'            <S t="0" d="2000" r="{max(0, num_segments - 1)}"/>\n'
                f'          </SegmentTimeline>\n'
                f'        </SegmentTemplate>'
            )
        return (
            f'        <SegmentTemplate timescale="1000" duration="2000" startNumber="0" '
            f'initialization="init_$RepresentationID$.mp4" '
            f'media="seg_$RepresentationID$_$Number%04d$.m4s{escaped_query}"/>'
        )

    lines = [
        '<?xml version="1.0" encoding="UTF-8"?>',
        f'<MPD xmlns="urn:mpeg:dash:schema:mpd:2011" type="{mpd_type}" '
        f'mediaPresentationDuration="PT{total_seconds}S" minBufferTime="PT2S" '
        f'profiles="urn:mpeg:dash:profile:isoff-live:2011">',
        f'  <Period id="0" duration="PT{total_seconds}S">',
        '    <AdaptationSet id="0" contentType="video" mimeType="video/mp4" codecs="avc1.4d401f">',
    ]
    if protection_xml:
        lines.append(protection_xml.rstrip('\n'))
    lines.extend([
        '      <Representation id="v_low" bandwidth="800000" width="640" height="360">',
        rep_media_xml('v_low'),
        '      </Representation>',
        '      <Representation id="v_high" bandwidth="2400000" width="1280" height="720">',
        rep_media_xml('v_high'),
        '      </Representation>',
        '    </AdaptationSet>',
    ])

    if include_audio:
        for as_id, rep_id, lang in (('1', 'a_en', 'en'), ('2', 'a_es', 'es')):
            lines.append(
                f'    <AdaptationSet id="{as_id}" contentType="audio" '
                f'mimeType="audio/mp4" codecs="mp4a.40.2" lang="{lang}">'
            )
            if protection_xml:
                lines.append(protection_xml.rstrip('\n'))
            lines.extend([
                f'      <Representation id="{rep_id}" bandwidth="128000" audioSamplingRate="48000">',
                rep_media_xml(rep_id),
                '      </Representation>',
                '    </AdaptationSet>',
            ])

    lines.extend([
        '  </Period>',
        '</MPD>',
    ])
    return Response('\n'.join(lines) + '\n', status=200, mimetype='application/dash+xml')


@app.route('/dash/init_<track>.mp4', methods=['GET'])
def dash_init(track):
    """Serves a deterministic fMP4 initialization segment for a DASH track."""
    payload = f'DASH-INIT-{track}:'.encode('ascii')
    return Response(payload, status=200, mimetype='video/mp4')


@app.route('/dash/seg_<track>_<int:idx>.m4s', methods=['GET'])
def dash_segment(track, idx):
    """Serves a deterministic DASH media segment with Range, delay, and fail_once."""
    fail_key = request.args.get('fail_once')
    if fail_key:
        with dash_lock:
            first_failure = fail_key not in dash_seen_fail_once
            if first_failure:
                dash_seen_fail_once.add(fail_key)
        if first_failure:
            return Response(f'Transient DASH failure for {fail_key}', status=500, mimetype='text/plain')

    size = int(request.args.get('size', '4096'))
    delay = float(request.args.get('delay', '0'))

    prefix = f'DASH-SEG-{track}-{idx:04d}:'.encode('ascii')
    fill_len = max(0, size - len(prefix))
    payload = prefix + bytes([((idx + sum(ord(c) for c in track)) % 251)] * fill_len)
    total_size = len(payload)

    range_header = request.headers.get('Range')
    status_code = 200
    start_byte = 0
    end_byte = total_size - 1
    if range_header:
        match = re.search(r'bytes=(\d+)-(\d*)', range_header)
        if match:
            start_byte = int(match.group(1))
            if match.group(2):
                end_byte = min(int(match.group(2)), total_size - 1)
            if start_byte > end_byte or start_byte >= total_size:
                return Response('Requested Range Not Satisfiable', status=416)
            status_code = 206

    sliced = payload[start_byte:end_byte + 1]
    headers = {
        'Accept-Ranges': 'bytes',
        'Content-Length': str(len(sliced)),
    }
    if status_code == 206:
        headers['Content-Range'] = f'bytes {start_byte}-{end_byte}/{total_size}'

    def generate():
        chunk_count = 4
        if delay <= 0 or len(sliced) < chunk_count:
            if delay > 0:
                time.sleep(delay)
            yield sliced
            return
        step = max(1, len(sliced) // chunk_count)
        per_chunk_delay = delay / chunk_count
        for offset in range(0, len(sliced), step):
            time.sleep(per_chunk_delay)
            yield sliced[offset:offset + step]

    return Response(stream_with_context(generate()), status=status_code, headers=headers, mimetype='video/iso.segment')


if __name__ == '__main__':
    # Use threaded=True to handle multiple concurrent requests if needed (Flask dev server default is threaded)
    app.run(host='127.0.0.1', port=8080)
