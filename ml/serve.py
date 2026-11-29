#!/usr/bin/env python3
"""Loopback-only intelligence service. Axum provides user authentication externally."""
import argparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import math
import threading
import time
from urllib.parse import parse_qs, urlparse
import torch
from inference import Forecaster
from news import latest_news


class NotFoundError(Exception):
    pass


class BadRequestError(Exception):
    pass


class App:
    def __init__(self):
        self.model = Forecaster()
        self.cache = {}
        self.lock = threading.Lock()
        self.key_locks = {}
        self.key_refs = {}
        self.permits = threading.BoundedSemaphore(4)

    def cached(self, key, ttl, loader):
        # Fast-path cache check without acquiring an upstream concurrency permit.
        now = time.monotonic()
        with self.lock:
            entry = self.cache.get(key)
            if entry and now - entry[0] < ttl:
                return entry[1]
            key_lock = self.key_locks.setdefault(key, threading.Lock())
            self.key_refs[key] = self.key_refs.get(key, 0) + 1
        try:
            with key_lock:
                now = time.monotonic()
                with self.lock:
                    entry = self.cache.get(key)
                if entry and now - entry[0] < ttl:
                    return entry[1]
                if not self.permits.acquire(blocking=False):
                    raise BlockingIOError('Service busy')
                try:
                    value = loader()
                finally:
                    self.permits.release()
                now = time.monotonic()
                with self.lock:
                    # Evict expired/oldest entries instead of wiping the entire cache.
                    if len(self.cache) >= 64:
                        expired = [k for k, (ts, t_ttl, _) in self.cache.items() if now - ts >= t_ttl]
                        for k in expired:
                            self.cache.pop(k, None)
                        while len(self.cache) >= 64:
                            oldest = min(self.cache, key=lambda k: self.cache[k][0])
                            self.cache.pop(oldest, None)
                    self.cache[key] = (now, ttl, value)
                return value
        finally:
            with self.lock:
                remaining = self.key_refs.get(key, 1) - 1
                if remaining <= 0:
                    self.key_refs.pop(key, None)
                    self.key_locks.pop(key, None)
                else:
                    self.key_refs[key] = remaining

    def get(self, path, query):
        if path == '/health/live':
            return {'status': 'ok', 'framework': 'PyTorch'}
        if path == '/v1/news':
            return self.cached('news', 300, latest_news)
        if path == '/v1/model':
            with self.model.lock:
                self.model.load()
                return self.model.state['card']
        if path == '/v1/forecast':
            if set(query) != {'latitude', 'longitude'} or len(query['latitude']) != 1 or len(query['longitude']) != 1:
                raise BadRequestError('Use latitude and longitude')
            try:
                lat = float(query['latitude'][0])
                lon = float(query['longitude'][0])
            except ValueError as error:
                raise BadRequestError('Invalid coordinates') from error
            if not math.isfinite(lat) or not math.isfinite(lon) or not (-6.9 <= lat <= -5.8 and 106.3 <= lon <= 107.3):
                raise BadRequestError('Location outside Greater Jakarta')
            # Round to 3 decimal places (~110m) so GPS jitter shares cache entries cleanly.
            cache_key = ('forecast', round(lat, 3), round(lon, 3), int(time.time() // 3600))
            return self.cached(cache_key, 600, lambda: self.model.forecast(lat, lon))
        raise NotFoundError('Unknown endpoint')


app = App()


class Handler(BaseHTTPRequestHandler):
    timeout = 15

    def do_GET(self):
        parsed = urlparse(self.path)
        try:
            value = app.get(parsed.path, parse_qs(parsed.query))
        except NotFoundError:
            self.reply(404, {'error': 'Not found'})
        except BadRequestError as error:
            self.reply(422, {'error': str(error)})
        except BlockingIOError:
            self.reply(503, {'error': 'Service busy'})
        except Exception as error:
            print(f'Request unavailable: {type(error).__name__}', flush=True)
            self.reply(503, {'error': 'Provider or trained model unavailable'})
        else:
            self.reply(200, value)

    def reply(self, status, value):
        try:
            data = json.dumps(value, allow_nan=False).encode()
        except ValueError:
            status = 503
            data = b'{"error":"Invalid numeric output"}'
        try:
            self.send_response(status)
            self.send_header('Content-Type', 'application/json')
            self.send_header('Content-Length', str(len(data)))
            self.end_headers()
            self.wfile.write(data)
        except (BrokenPipeError, ConnectionResetError, OSError):
            pass

    def log_message(self, format, *args):
        pass


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--port', type=int, default=8001)
    args = parser.parse_args()
    if not (1 <= args.port <= 65535):
        parser.error('port must be between 1 and 65535')
    torch.set_num_threads(2)
    server = ThreadingHTTPServer(('127.0.0.1', args.port), Handler)
    server.daemon_threads = True
    print(f'Intelligence service on http://127.0.0.1:{args.port}', flush=True)
    server.serve_forever()


if __name__ == '__main__':
    main()
