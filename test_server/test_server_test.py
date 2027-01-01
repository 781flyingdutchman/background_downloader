
import unittest
import requests
import time
import threading
import socket
import os
import sys

# Add the directory containing test_server.py to the path
sys.path.append(os.path.dirname(os.path.abspath(__file__)))

from test_server import app

# Port to run the test server on
TEST_PORT = 8081
BASE_URL = f"http://127.0.0.1:{TEST_PORT}"

class TestServerTestCase(unittest.TestCase):
    
    @classmethod
    def setUpClass(cls):
        # Start the Flask app in a separate thread
        cls.server_thread = threading.Thread(target=app.run, kwargs={'host': '127.0.0.1', 'port': TEST_PORT})
        cls.server_thread.daemon = True
        cls.server_thread.start()
        
        # Give the server a moment to start
        time.sleep(1)

    def test_index(self):
        response = requests.get(f"{BASE_URL}/")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.text, "Local Test Server Running")

    def test_fail(self):
        response = requests.get(f"{BASE_URL}/fail")
        self.assertEqual(response.status_code, 403)

    def test_echo_post(self):
        data = {'test': 'data'}
        response = requests.post(f"{BASE_URL}/echo_post", json=data)
        self.assertEqual(response.status_code, 200)
        json_resp = response.json()
        self.assertEqual(json_resp['json'], data)

    def test_echo_get(self):
        response = requests.get(f"{BASE_URL}/echo_get?json=true&param=val", headers={'X-Header': 'val'})
        self.assertEqual(response.status_code, 200)
        json_resp = response.json()
        self.assertEqual(json_resp['args']['param'], 'val')
        self.assertEqual(json_resp['headers']['X-Header'], 'val')

    def test_redirect(self):
        # Using allow_redirects=False to verify the 302 first, or True to follow
        response = requests.get(f"{BASE_URL}/redirect", allow_redirects=True)
        self.assertEqual(response.status_code, 200)
        # Should end up at echo_get?redirected=true. 
        # The redirect URL is '/echo_get?redirected=true'.
        # So we expect the string representation.
        self.assertIn("'redirected': 'true'", response.text)

    def test_multiple_redirects(self):
        response = requests.get(f"{BASE_URL}/redirect?count=10", allow_redirects=True)
        self.assertEqual(response.status_code, 200)
        self.assertIn("'redirected': 'true'", response.text)
        self.assertIn("'hops': '10'", response.text)

    def test_upload_file(self):
        files = {'file': ('test.txt', 'content')}
        response = requests.post(f"{BASE_URL}/upload_file", files=files)
        self.assertEqual(response.status_code, 200)

    def test_upload_concurrency(self):
        requests.get(f"{BASE_URL}/upload_concurrency") # reset the maximum
        # 3 uploads at once, each held for 1s
        threads = [threading.Thread(target=requests.post, args=(f"{BASE_URL}/upload_hold?seconds=1",),
                                    kwargs={'data': b'A' * 20 * 1024}) for _ in range(3)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertEqual(requests.get(f"{BASE_URL}/upload_concurrency").text, '3')
        self.assertEqual(requests.get(f"{BASE_URL}/upload_concurrency").text, '0')

    def test_upload_hold_stops_counting_when_client_disconnects(self):
        requests.get(f"{BASE_URL}/upload_concurrency") # reset the maximum
        body = b'A' * 1024
        sock = socket.create_connection(('127.0.0.1', TEST_PORT))
        sock.sendall(b'POST /upload_hold?seconds=10 HTTP/1.1\r\nHost: 127.0.0.1\r\n'
                     + f'Content-Length: {len(body)}\r\n\r\n'.encode() + body)
        time.sleep(0.5)
        self.assertEqual(requests.get(f"{BASE_URL}/upload_concurrency").text, '1')
        sock.close()
        time.sleep(0.5)
        requests.get(f"{BASE_URL}/upload_concurrency") # returns the 1 in flight at the last reset
        self.assertEqual(requests.get(f"{BASE_URL}/upload_concurrency").text, '0')

    def test_httpbin_get(self):
        response = requests.get(f"{BASE_URL}/get?p=1")
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()['args']['p'], '1')

    def test_httpbin_cookies(self):
        cookies = {'c1': 'v1'}
        response = requests.get(f"{BASE_URL}/cookies", cookies=cookies)
        self.assertEqual(response.status_code, 200)
        self.assertEqual(response.json()['cookies']['c1'], 'v1')

    def test_file_delay_5MB(self):
        start_time = time.time()
        # Not downloading content to avoid long wait/memory, just checking headers if possible? 
        # But to trigger delay (which is before sending file), we need to request it.
        # Requests.get downloads body by default. Stream=True might download headers first?
        # The sleep happens before send_from_directory, so TTFB will be delayed.
        try:
             requests.get(f"{BASE_URL}/files/5MB-test.ZIP", timeout=5) 
        except requests.exceptions.ReadTimeout:
             # If it times out (and we set timeout < delay), that confirms delay... 
             # wait, delay is 1s. Timeout 5 should pass.
             pass
        
        duration = time.time() - start_time
        # Duration should be at least 1s
        self.assertGreaterEqual(duration, 1.0)
    
    def test_file_delay_57MB(self):
        # This has a 10s delay.
        start_time = time.time()
        # requests timeout applies to inter-chunk gaps, so it won't timeout if we send data regularly.
        # We should just measure the total time.
        requests.get(f"{BASE_URL}/files/57MB-test.ZIP")
        
        duration = time.time() - start_time
        # Duration should be at least 8s (allowing for some variance/overhead)
        self.assertGreaterEqual(duration, 8.0)

    def test_tus_endpoints(self):
        requests.post(f"{BASE_URL}/tus/reset")
        payload = b"hello tus world!"
        create_resp = requests.post(
            f"{BASE_URL}/tus/files?fail_once=t1&partial_fail=true",
            headers={
                "Tus-Resumable": "1.0.0",
                "Upload-Length": str(len(payload)),
                "Upload-Metadata": "filename dGVzdC50eHQ=",
            },
        )
        self.assertEqual(create_resp.status_code, 201)
        upload_url = f"{BASE_URL}{create_resp.headers['Location']}"

        # First PATCH fails after committing half of first 8 bytes
        p1 = requests.patch(
            upload_url,
            data=payload[:8],
            headers={
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": "0",
                "Content-Type": "application/offset+octet-stream",
            },
        )
        self.assertEqual(p1.status_code, 500)

        head_resp = requests.head(upload_url, headers={"Tus-Resumable": "1.0.0"})
        self.assertEqual(head_resp.status_code, 200)
        self.assertEqual(head_resp.headers["Upload-Offset"], "4")

        p2 = requests.patch(
            upload_url,
            data=payload[4:],
            headers={
                "Tus-Resumable": "1.0.0",
                "Upload-Offset": "4",
                "Content-Type": "application/offset+octet-stream",
            },
        )
        self.assertEqual(p2.status_code, 204)
        self.assertEqual(p2.headers["Upload-Offset"], str(len(payload)))
        resource_path = create_resp.headers["Location"].split("?")[0]
        self.assertEqual(requests.get(f"{BASE_URL}{resource_path}/data").content, payload)

    def test_s3_multipart_endpoints(self):
        requests.post(f"{BASE_URL}/s3/reset")
        init_resp = requests.post(f"{BASE_URL}/s3/object/folder/file.bin?uploads")
        self.assertEqual(init_resp.status_code, 200)
        import xml.etree.ElementTree as ET
        upload_id = ET.fromstring(init_resp.text).find("UploadId").text

        part1 = b"AAAA" * 100
        part2 = b"BBBB" * 50
        expired = requests.put(
            f"{BASE_URL}/s3/object/folder/file.bin?partNumber=1&uploadId={upload_id}&sig=expired",
            data=part1,
        )
        self.assertEqual(expired.status_code, 403)

        r1 = requests.put(
            f"{BASE_URL}/s3/object/folder/file.bin?partNumber=1&uploadId={upload_id}",
            data=part1,
        )
        r2 = requests.put(
            f"{BASE_URL}/s3/object/folder/file.bin?partNumber=2&uploadId={upload_id}",
            data=part2,
        )
        self.assertEqual(r1.status_code, 200)
        self.assertEqual(r2.status_code, 200)

        complete_xml = (
            f"<CompleteMultipartUpload>"
            f"<Part><PartNumber>1</PartNumber><ETag>{r1.headers['ETag']}</ETag></Part>"
            f"<Part><PartNumber>2</PartNumber><ETag>{r2.headers['ETag']}</ETag></Part>"
            f"</CompleteMultipartUpload>"
        )
        comp_resp = requests.post(
            f"{BASE_URL}/s3/object/folder/file.bin?uploadId={upload_id}",
            data=complete_xml,
            headers={"Content-Type": "application/xml"},
        )
        self.assertEqual(comp_resp.status_code, 200)
        self.assertEqual(
            requests.get(f"{BASE_URL}/s3/object/folder/file.bin/data").content,
            part1 + part2,
        )

    def test_gcs_resumable_endpoints(self):
        requests.post(f"{BASE_URL}/gcs/reset")
        payload = b"0123456789ABCDEF"
        init_resp = requests.post(
            f"{BASE_URL}/gcs/upload?uploadType=resumable&fail_once=g1&commit_before_fail=true",
            json={"name": "sample.bin"},
            headers={
                "X-Upload-Content-Type": "application/octet-stream",
                "X-Upload-Content-Length": str(len(payload)),
            },
        )
        self.assertEqual(init_resp.status_code, 200)
        session_url = f"{BASE_URL}{init_resp.headers['Location']}"

        # Chunk 1 commits then fails 503
        r1 = requests.put(
            session_url,
            data=payload[:8],
            headers={"Content-Range": f"bytes 0-7/{len(payload)}"},
        )
        self.assertEqual(r1.status_code, 503)

        # Retry same range -> 308 Resume Incomplete with Range: bytes=0-7
        r1_retry = requests.put(
            session_url,
            data=payload[:8],
            headers={"Content-Range": f"bytes 0-7/{len(payload)}"},
        )
        self.assertEqual(r1_retry.status_code, 308)
        self.assertEqual(r1_retry.headers["Range"], "bytes=0-7")

        # Final chunk -> 200 OK JSON
        r2 = requests.put(
            session_url,
            data=payload[8:],
            headers={"Content-Range": f"bytes 8-15/{len(payload)}"},
        )
        self.assertEqual(r2.status_code, 200)
        self.assertEqual(r2.json()["metadata"]["name"], "sample.bin")
        session_path = init_resp.headers["Location"].split("?")[0]
        self.assertEqual(requests.get(f"{BASE_URL}{session_path}/data").content, payload)

    def test_weak_etag_and_range(self):
        resp = requests.get(f"{BASE_URL}/files/1MB-test.bin?weak_etag=true")
        self.assertEqual(resp.status_code, 200)
        etag = resp.headers.get('ETag', '')
        self.assertTrue(etag.startswith('W/"'), f"Expected weak ETag, got {etag!r}")

        range_resp = requests.get(
            f"{BASE_URL}/files/1MB-test.bin?weak_etag=true",
            headers={'Range': 'bytes=0-1023'},
        )
        self.assertEqual(range_resp.status_code, 206)
        self.assertEqual(range_resp.headers.get('ETag'), etag)
        self.assertEqual(len(range_resp.content), 1024)

if __name__ == '__main__':
    unittest.main()
